# Next Prompt

[English](./README.md) | [简体中文](./README.zh-CN.md) | [繁體中文](./README.zh-TW.md) | [日本語](./README.ja.md) | [한국어](./README.ko.md) | [Español](./README.es.md) | **Français** | [Deutsch](./README.de.md)

Un plugin d'assistance unifié pour Antigravity Desktop, l'IDE et `agy` CLI (ID du plugin : `next-prompt`, `v0.2.0`). Il réunit dans un seul plugin Node.js la **prédiction des suggestions de prompt suivant** et le **nommage automatique des conversations en arrière-plan** (y compris le registre d'utilisation et la Skill intégrée `agy-title`). Après chaque tour de conversation, un unique hook `Stop` route dynamiquement entre le **mode combiné (suggestions + titre)**, le **mode suggestions uniquement** et le **mode titre uniquement**, accompagné d'un panneau latéral MCP App, d'une double fenêtre flottante native macOS (`NextPrompt.app`) et d'une TUI compagnon pour `tmux` en terminal.

## Fonctionnalités clés

### 1. Routage unifié du hook `Stop` et séparation physique des états
- **Interrupteurs maître/esclavo orthogonaux** : les suggestions de prompt (`enabled`, couvrant toujours Desktop, IDE et CLI) et le nommage automatique (`titleEnabled` + `titleEnableCli`) se contrôlent séparément. Par défaut, Desktop, IDE et CLI utilisent le **mode combiné en un seul appel** (`prompts/combined.md` + `gemini-helium-low`). Mettre les suggestions en pause bascule de façon transparente vers le **mode titre uniquement** (`prompts/naming.md` + `gemini-helium-low`, sans écrire de cache de suggestions ni lancer la fenêtre flottante).
- **Moteur complet de protection des titres** : validation du format d'emoji en 8 catégories, verrouillage automatique lors d'un renommage externe, contournement sans appel modèle pour les salutations/acquiescements triviaux, migration des anciens formats de titres, prévention des doublons sur 3 sources avec nouvelle tentative (en enregistrant d'abord les suggestions à l'état `ready` en mode `combined` pour éviter de bloquer l'interface), filtrage RPC inter-clients, protection SQLite `fail-closed`, écriture double canal et filtrage des sous-agents sur deux niveaux (Hook et Worker).
- **Séparation physique entre données volatiles et persistantes** : le cache de suggestions est stocké dans `threads/` et `index.json` (vidable en un clic depuis la fenêtre flottante), tandis que les verrous manuels de titres et leurs références sont conservés dans `title_states/` afin qu'un effacement de l'historique ne déverrouille jamais un titre épinglé.
- **Registre d'utilisation unifié et migration idempotente** : chaque appel autonome à un modèle léger est consigné par date UTC dans `usage/YYYY-MM-DD.jsonl` (sans stocker le contenu des conversations). Les utilisateurs migrant depuis les anciens plugins `agy-next-prompt` / `agy-title` récupèrent automatiquement verrous, historique d'utilisation et configuration au premier démarrage sans supprimer les anciens dossiers.

### 2. Panneau latéral (MCP App)
Ouvrez **Next Prompt** dans le panneau auxiliaire droit d'Antigravity (`open_next_prompt`) :
- **Envoi en un clic** : appelle `app.sendMessage()` pour envoyer directement dans la conversation active.
- **Modifier et envoyer** : déplie l'édition en ligne et utilise `Cmd/Ctrl + Enter` pour envoyer (appuyez sur `Tab` dans le panneau pour ajuster rapidement la première suggestion).
- **Copie en un clic** : copie dans le presse-papiers pour retouche manuelle.
- **Sélecteur de fils et tiroir de réglages** : configurez la prédiction automatique, la maintenance combinée des titres, le flou verre dépoli, le support CLI, la langue de l'interface, le modèle, l'intervalle d'actualisation du quota, les raccourcis globaux et le nombre de suggestions (`1–3`).

### 3. Double fenêtre flottante native macOS (`NextPrompt.app`)
Conçue avec une esthétique verre gris indigo plat assortie à la barre Overview d'Antigravity et des panneaux sans vol de focus (`NonActivatingPanel`), composée de deux fenêtres à positionnement indépendant :
- **Compagnon pixelisé sans bordure** : 4 mascottes pixelisées au choix (Crabe de Feu, Chat Violet, Dragon Blanc, Baleine Bleue) dotées de poses animées. Clic droit pour changer de mascotte, prévisualiser les poses ou quitter ; affiche une bulle d'état de 3 secondes au-dessus du compagnon lors des transitions ; cliquez pour déplier/replier le panneau ou glissez pour l'aimanter ou mémoriser sa position.
- **Panneau flottant de suggestions autonome** :
  - **Barre d'outils supérieure** : à gauche, mini logo synchronisé avec l'état, navigation précédent/suivant dans l'historique, indicateur de page permanent (ex. `1/4`) et bouton d'effacement ; à droite, alerte d'autorisation d'Accessibilité (si absente), pause/reprise, régénération, mode compact, changement de thème, disposition horizontale/verticale, épinglage au premier plan, verrouillage de déplacement, vue des réglages, réduction et fermeture.
  - **Liste d'historique des conversations** : regroupe les sessions par `APP / CLI / IDE` avec horodatages relatifs ou horaires (ex. `À l'instant`, `Il y a 2 min`, `21:47`). Conserve le titre d'origine en orange gras pendant la génération, affiche les boutons réessayer/supprimer en cas d'échec et filtre automatiquement les fils de sous-agents.
  - **Interactions rapides** : cliquez sur le corps d'une carte pour remplir le champ de saisie ; survolez les prompts longs tronqués pour afficher le texte intégral dans une infobulle multiligne ; utilisez les boutons de droite pour remplir et envoyer (`Cmd+V` + `Return`) ou copier. L'envoi replie le panneau en douceur, tandis que copier ou remplir seul le laisse ouvert ; les nouvelles suggestions générées déplient automatiquement le panneau et basculent sur le dernier fil.
  - **Vue de réglages intégrée** : configure la langue de l'interface, le nombre de suggestions, le modèle de prédiction, l'intervalle de rafraîchissement du quota, la synchronisation avec la conversation APP active, le flou dépoli et l'opacité en direct, l'échelle de l'interface (`80%–120%`), l'état d'installation du plugin Antigravity, l'effacement de l'historique, l'enregistrement de raccourcis globaux personnalisés et affiche la version en bas de page.
  - **Distribution autonome et installation hors ligne en un clic** : embarque un `plugin-bundle` sans `node_modules` (incluant `dist/mcp-server.mjs` et `dist/panel.html` en fichier unique) dans `NextPrompt.app/Contents/Resources/`. Si `NextPrompt.app` est lancé sans le plugin installé, la fenêtre flottante et les réglages proposent une installation hors ligne en un clic vers `~/.gemini/config/plugins/next-prompt` (en résolvant automatiquement un chemin absolu stable de `node` dans `mcp_config.json`).

#### Raccourcis globaux (fenêtre flottante macOS)

La fenêtre flottante utilise Quartz `CGEvent.tapCreate` pour distinguer les touches matérielles `Command` gauche et droite. Tous les raccourcis par défaut peuvent être personnalisés par enregistrement direct dans les réglages. Par défaut, `1 / 2 / 3` acceptent **`Command` gauche ou droite**, tandis que les raccourcis de contrôle n'interceptent que **`Command` droite**, laissant intacts les raccourcis standards avec `Command` gauche (`A / C / I / R / H`) :

| Raccourci | Command actif | Action | Comportement du côté non intercepté |
| :--- | :--- | :--- | :--- |
| `Cmd + 1 / 2 / 3` | **`Command` gauche ou droite** | Insérer la suggestion `1 / 2 / 3` (laisse ouvert, sans envoi auto) | — |
| `Cmd droite + A / C / I` | `Command` droite uniquement | Basculer vers l'onglet `APP / CLI / IDE` (déplie si replié) | `Cmd gauche + A / C / I` inchangé |
| `Cmd droite + ← / →` | `Command` droite uniquement | Parcourir l'historique plus ancien / récent de l'onglet actif | `Cmd gauche + ← / →` début/fin de ligne |
| `Cmd droite + Delete (⌫)` | `Command` droite uniquement | Ouvrir la bulle de confirmation pour effacer l'historique de l'onglet | `Cmd gauche + ⌫` supprimer la ligne |
| `Cmd droite + P` | `Command` droite uniquement | Mettre en pause / reprendre la prédiction automatique | `Cmd gauche + P` imprimer / palette |
| `Cmd droite + R` | `Command` droite uniquement | Régénérer les suggestions pour la conversation active | `Cmd gauche + R` actualiser |
| `Cmd droite + M` | `Command` droite uniquement | Basculer le mode compact (1 élément / liste complète) | `Cmd gauche + M` réduire |
| `Cmd droite + L` | `Command` droite uniquement | Basculer la disposition horizontale / verticale | `Cmd gauche + L` barre d'adresse |
| `Cmd droite + D` | `Command` droite uniquement | Changer l'apparence (Système / Clair / Sombre) | `Cmd gauche + D` favori / multicurseur |
| `Cmd droite + T` | `Command` droite uniquement | Basculer l'épinglage au premier plan (tous les espaces / suivre Antigravity) | `Cmd gauche + T` nouvel onglet |
| `Cmd droite + H` | `Command` droite uniquement | Replier / déplier la fenêtre flottante | `Cmd gauche + H` masquer l'app |

> Remarque : `×` (quitter la fenêtre flottante) n'est volontairement associé à aucun raccourci global afin d'éviter les fermetures accidentelles.

> Conseils :
> - L'interception globale des touches nécessite l'autorisation **Accessibilité** (et sur certaines versions de macOS, **Surveillance de l'entrée** pour les taps `.keyDown` actifs). Accessibilité s'applique immédiatement sans redémarrage ; accorder Surveillance de l'entrée nécessite de relancer la fenêtre flottante une fois.
> - L'insertion attend le relâchement physique de `Command` (jusqu'à `250ms`) afin de ne pas perturber `Cmd+A / Cmd+V`, et ignore les répétitions de touche maintenue.

### 4. Interface multilingue (8 langues)
- Prend en charge 8 langues sur la fenêtre flottante macOS, le panneau latéral MCP App, la CLI et la TUI `tmux` : **anglais (`en`), chinois simplifié (`zh-CN`), chinois traditionnel (`zh-TW`), japonais (`ja`), coréen (`ko`), espagnol (`es`), français (`fr`) et allemand (`de`)**.
- Utilise `language: "auto"` par défaut pour détecter automatiquement la langue du système (avec repli sur l'anglais si non reconnue), et permet un changement à chaud sans redémarrage depuis le panneau latéral, les réglages macOS, la CLI (`config --language <code>`) ou la touche `L` dans la TUI `tmux`.

## Prérequis et installation

Prérequis :
- **Node.js `>= 22.13.0`** (`node:sqlite` intégré sans drapeau pour le filtrage des sous-agents, la vérification des doublons, la détection IDE et le nettoyage des sessions temporaires)
- **Plateforme** : macOS / environnements shell POSIX (macOS 12.0+ Universal pour la fenêtre flottante native)
- **`agy` CLI** authentifié et Antigravity
- La compilation de la fenêtre flottante macOS depuis les sources requiert Xcode Command Line Tools (`/usr/bin/swiftc`, `/usr/bin/codesign`)

### Option A : Paquets hors ligne précompilés (recommandé)

Téléchargez depuis [GitHub Releases](https://github.com/wchaojie/NextPrompt/releases) :

- **macOS (Apple Silicon et Intel Universal)** :
  1. Téléchargez `NextPrompt-v0.2.0-macos-universal.dmg` (ou `.zip`) et glissez `NextPrompt.app` dans `/Applications`.
  2. La version open source n'étant pas notariée par Apple, supprimez l'attribut de quarantaine au premier lancement si Gatekeeper bloque l'application :
     ```bash
     xattr -dr com.apple.quarantine /Applications/NextPrompt.app
     open /Applications/NextPrompt.app
     ```
  3. Cliquez sur **Installation en un clic** dans la fenêtre flottante pour déployer le plugin embarqué sans `node_modules` dans `~/.gemini/config/plugins/next-prompt`, puis rechargez ou redémarrez Antigravity.

- **Linux / Debian (`tmux`) ou déploiement hors ligne manuel** :
  ```bash
  mkdir -p ~/.gemini/config/plugins
  tar -xzf NextPrompt-plugin-v0.2.0.tar.gz -C ~/.gemini/config/plugins
  node ~/.gemini/config/plugins/next-prompt/src/cli.mjs doctor
  ```

### Option B : Compiler depuis les sources

```bash
git clone git@github.com:wchaojie/NextPrompt.git
cd NextPrompt
npm install
npm run build:ui
npm run build:overlay   # macOS uniquement ; installe dans /Applications/NextPrompt.app avec plugin-bundle intégré
```

Installez le plugin dans le répertoire global d'Antigravity (au choix) :

```bash
# Méthode 1 : Installation via CLI
agy plugin install .
# Méthode 2 : Copier tout le répertoire (avec dist/ et node_modules/ compilés)
cp -R . ~/.gemini/config/plugins/next-prompt
# Méthode 3 (macOS recommandé) : Ouvrez /Applications/NextPrompt.app et cliquez sur Installation en un clic (sans node_modules)
```

### Note sur le chemin Node (utilisateurs `fnm` / `nvm`)

Les hôtes Antigravity lancés en mode graphique peuvent ne pas hériter des chemins `fnm` / `nvm` initialisés par le shell. Si le serveur MCP ne démarre pas, remplacez `"command": "node"` dans le fichier `mcp_config.json` installé par un chemin absolu stable de `node` (par exemple `~/.local/share/fnm/aliases/default/bin/node`, en évitant les chemins multishell éphémères). L'installation en un clic sur macOS configure ce chemin automatiquement.

### Autorisation d'Accessibilité macOS (insertion / envoi automatique)

1. Sans autorisation, un clic sur une suggestion bascule en toute sécurité sur la copie dans le presse-papiers et un bouclier orange apparaît dans la barre d'outils.
2. Ajoutez et activez `/Applications/NextPrompt.app` dans **Réglages Système → Confidentialité et sécurité → Accessibilité** (et **Surveillance de l'entrée** si nécessaire pour les raccourcis globaux).
3. `overlay/build.mjs` privilégie automatiquement un certificat de signature local fixe nommé `"NextPrompt Local Code Signing"` (ou `OVERLAY_CODESIGN_IDENTITY`) pour préserver les autorisations après recompilation ; à défaut, il utilise une signature ad-hoc.

## Commandes CLI courantes

Point d'entrée unifié : `src/cli.mjs` (`src/hook.mjs` reste rétrocompatible avec toutes les anciennes sous-commandes) :

```bash
node ./src/cli.mjs doctor               # Vérifier l'environnement (sqliteOk, anciens conflits), la config, tmux et la fenêtre flottante
node ./src/cli.mjs status               # Afficher les conversations récentes, prédictions et titres suivis
node ./src/cli.mjs suggest <CID> --force # Forcer la régénération des suggestions pour une conversation
node ./src/cli.mjs config --overlay false  # Désactiver la fenêtre flottante sur Linux/Debian sans interface graphique
node ./src/cli.mjs config --language fr # Définir la langue de l'interface (auto|zh-CN|zh-TW|en|ja|ko|es|fr|de)
node ./src/cli.mjs tui                  # Lancer la TUI compagnon en terminal (panneau scindé permanent)
node ./src/cli.mjs tui --popup --pane %3 # Lancer la TUI en popup tmux liée au panneau cible
node ./src/cli.mjs inject 1 --pane %3   # Insérer la suggestion n°1 dans le panneau tmux cible (--send pour envoyer)
node ./src/cli.mjs overlay start        # Démarrer la fenêtre flottante native macOS
node ./src/cli.mjs overlay stop         # Arrêter la fenêtre flottante native macOS
node ./src/cli.mjs overlay status       # Vérifier l'état du processus de la fenêtre flottante

# Gestion du nommage automatique (également appelable via la Skill intégrée skills/agy-title)
node ./src/cli.mjs title status         # Voir la configuration des titres, le compteur suivi et les 5 derniers journaux d'audit
node ./src/cli.mjs title usage          # Résumer l'utilisation des modèles légers sur 30 jours par total, modèle et usage
node ./src/cli.mjs title rename         # Prévisualiser un nouveau titre pour le fil actif (--apply pour l'écrire)
node ./src/cli.mjs title lock           # Épingler le titre du fil actif (unlock pour déverrouiller)
node ./src/cli.mjs title pause          # Mettre en pause le nommage automatique globalement (resume conserve le réglage CLI)
node ./src/cli.mjs title configure --model gemini-4-carbon-low --no-enable-cli
```

### TUI compagnon `tmux` pour Linux / Debian

Pour les serveurs Debian / Linux sans bureau ou les flux SSH (aucune dépendance de compilation native) :

1. Activez la prédiction CLI et désactivez la fenêtre flottante macOS :
   ```bash
   node ~/.gemini/config/plugins/next-prompt/src/cli.mjs config --overlay false
   ```
2. Utilisez un panneau scindé persistant ou des raccourcis (`~/.tmux.conf`, `tmux >= 3.2` requis pour popup) :
   ```bash
   # Panneau inférieur persistant
   tmux split-window -v -l 8 "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs tui --pane #{pane_id}"
   ```
   ```tmux
   # Popup sans encombrement et insertion sans perte de focus
   bind-key -n M-p display-popup -E -w 75% -h 45% "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs tui --popup --pane #{pane_id}"
   bind-key -n M-1 run-shell "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs inject 1 --pane #{pane_id}"
   bind-key -n M-2 run-shell "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs inject 2 --pane #{pane_id}"
   bind-key -n M-3 run-shell "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs inject 3 --pane #{pane_id}"
   ```
   - **Changement de langue** : appuyez sur `L` dans la TUI pour faire défiler les langues prises en charge.
   - **Sécurité et repli** : avant d'injecter, vérifie que le panneau cible est actif et exécute `agy` (extensible via `AGY_NEXT_PROMPT_TMUX_ALLOWED_CMDS` ou contournable avec `--force-pane`) ; sinon bascule proprement vers OSC 52 (fonctionne via SSH) ou `wl-copy`/`xclip`.

## Structure des répertoires

```text
NextPrompt/
├── LICENSE                 # Licence GNU GPL-3.0
├── README.md               # Documentation par défaut (anglais)
├── README.zh-CN.md         # Documentation en chinois simplifié
├── README.zh-TW.md         # Documentation en chinois traditionnel
├── README.ja.md            # Documentation en japonais
├── README.ko.md            # Documentation en coréen
├── README.es.md            # Documentation en espagnol
├── README.fr.md            # Documentation en français
├── README.de.md            # Documentation en allemand
├── plugin.json             # Manifeste du plugin
├── hooks.json              # Configuration du hook de cycle de vie Stop
├── mcp_config.json         # Configuration du serveur MCP (next-prompt_next_prompt)
├── package.json            # Dépendances, scripts de build et de test
├── assets/logo.png         # Icône du plugin
├── locales/                # Dictionnaires JSON unifiés pour 8 langues (zh-CN/zh-TW/en/ja/ko/es/fr/de)
├── prompts/
│   ├── combined.md         # Règles de prédiction combinée titre + prompt suivant
│   ├── suggest.md          # Règles de prédiction suggestions uniquement
│   └── naming.md           # Règles de nommage titre uniquement
├── skills/
│   └── agy-title/          # Skill intégrée de gestion du nommage automatique
├── src/
│   ├── config.mjs          # Configuration plate unifiée, synchronisation ciblée et liste blanche des modèles
│   ├── i18n.mjs            # Détection de locale, repli et moteur de traduction
│   ├── migration.mjs       # Migration idempotente sûre et reprise depuis l'ancien agy-title
│   ├── usage-ledger.mjs    # Registre d'utilisation des modèles légers
│   ├── hook.mjs            # Hook Stop, routeur 3 modes, worker en arrière-plan et CLI héritée
│   ├── cli.mjs             # Point d'entrée CLI unifié (incluant les sous-commandes title)
│   ├── predictor.mjs       # Exécuteur isolé agy CLI (3 modes + repli indépendant)
│   ├── title-sync.mjs      # Moteur complet de titres, isolation title_states/ et écriture double canal
│   ├── storage.mjs         # Index de fils (jusqu'à 20), verrous de fichier et persistance atomique
│   ├── transcript.mjs      # Analyse de transcript.jsonl, empreintes de déduplication et filtrage sous-agents
│   ├── overlay.mjs         # Gestionnaire du cycle de vie du processus flottant macOS
│   ├── tmux.mjs            # Injection sécurisée tmux Linux/Debian et repli presse-papiers
│   ├── tui.mjs             # TUI compagnon en terminal (scindé / popup)
│   └── mcp-server.mjs      # Serveur MCP stdio et hébergement des ressources ui://
├── ui/
│   ├── build.mjs           # Bundler esbuild mono-fichier -> dist/panel.html
│   └── src/                # Frontend du panneau latéral MCP App (HTML/CSS/TS, avec i18n)
├── overlay/
│   ├── build.mjs           # Compilateur Swift, packager hors ligne plugin-bundle et signature -> NextPrompt.app
│   ├── assets/             # AppIcon.icns des 4 mascottes et ressources logo
│   └── src/                # Double fenêtre flottante native macOS (main.swift + Core/ incl. I18n & PluginInstaller + Views/ + Controller/)
└── tests/
    ├── backend.test.mjs        # Tests flux backend, synchro flottante et protocole MCP stdio
    ├── i18n.test.mjs           # Tests parité des clés 8 langues, scan statique, repli et i18n UI/TUI
    ├── title-engine.test.mjs   # Tests moteur de titres, 3 modes, migration et filtrage sous-agents
    ├── tui-tmux.test.mjs       # Tests TUI terminal et injection sécurisée tmux
    └── usage-ledger.test.mjs   # Tests enregistrement et agrégation du registre d'utilisation
```

## Développement et tests

```bash
npm run build:ui
npm run build:overlay
npm test
```

Les tests définissent automatiquement `AGY_NEXT_PROMPT_DISABLE_OVERLAY=1` afin qu'aucune fenêtre flottante réelle ne s'ouvre pendant leur exécution. La configuration et le cache d'exécution sont stockés dans `~/.gemini/antigravity/plugin_data/next-prompt/`.

## Licence et remerciements

- Publié sous licence [GNU General Public License v3.0](./LICENSE) (GPL-3.0).
- Les sprites pixelisés et animations des 4 mascottes de la fenêtre flottante macOS sont adaptés de [RMvdesi/obsidian-prism](https://github.com/RMvdesi/obsidian-prism) (GPL-3.0).
