# Next Prompt

[English](./README.md) | [简体中文](./README.zh-CN.md) | [繁體中文](./README.zh-TW.md) | [日本語](./README.ja.md) | [한국어](./README.ko.md) | **Español** | [Français](./README.fr.md) | [Deutsch](./README.de.md)

Un complemento de asistencia unificado para Antigravity Desktop, IDE y `agy` CLI (ID del complemento: `next-prompt`, `v0.2.0`). Combina la **predicción de sugerencias para el siguiente prompt** y el **nombrado automático de conversaciones en segundo plano** (incluido el registro de uso y la Skill integrada `agy-title`) en un único complemento de Node.js. Al finalizar cada turno de conversación, un solo hook `Stop` enruta dinámicamente entre el **modo combinado (sugerencias + título)**, el **modo solo sugerencias** y el **modo solo título**, junto con un panel lateral MCP App, una ventana flotante dual nativa de macOS (`NextPrompt.app`) y una TUI complementaria para `tmux` en terminal.

## Características principales

### 1. Enrutamiento unificado del hook `Stop` y separación física de estados
- **Interruptores maestro/esclavo independientes**: las sugerencias de prompts (`enabled`, que supervisa automáticamente Desktop, IDE y CLI) y el nombrado automático de conversaciones (`titleEnabled` + `titleEnableCli`) se controlan por separado. Por defecto, Desktop, IDE y CLI usan el **modo combinado en una sola llamada** (`prompts/combined.md` + `gemini-helium-low`). Al pausar las sugerencias, el nombrado automático pasa sin interrupciones al **modo solo título** (`prompts/naming.md` + `gemini-helium-low`, sin escribir caché de sugerencias ni abrir la ventana flotante).
- **Motor completo de protección de títulos**: incluye validación de formato con 8 categorías de emojis, bloqueo automático al renombrar externamente, omisión sin llamadas al modelo para saludos o confirmaciones triviales, migración de títulos heredados, prevención de duplicados desde 3 fuentes con reintento (guardando primero las sugerencias en estado `ready` en modo `combined` para no bloquear la interfaz), control RPC entre clientes, protección SQLite `fail-closed`, escritura de doble canal y filtrado de subagentes en doble capa (Hook y Worker).
- **Separación física entre datos volátiles y persistentes**: la caché de sugerencias se guarda en `threads/` e `index.json` (se puede vaciar en un clic desde la ventana flotante), mientras que los bloqueos manuales de títulos y las referencias base se almacenan por separado en `title_states/`, de modo que limpiar el historial nunca desbloquea títulos fijados.
- **Registro de uso unificado y migración idempotente**: cada llamada independiente a un modelo ligero se registra por fecha UTC en `usage/YYYY-MM-DD.jsonl` (sin guardar el contenido de las conversaciones). Los usuarios que actualicen desde los complementos heredados `agy-next-prompt` / `agy-title` heredan automáticamente bloqueos, uso y configuración en el primer arranque sin eliminar los directorios anteriores.

### 2. Panel lateral (MCP App)
Abre **Next Prompt** en el panel auxiliar derecho de Antigravity (`open_next_prompt`):
- **Envío en un clic**: invoca `app.sendMessage()` para enviar directamente a la conversación activa.
- **Editar y enviar**: despliega la edición en línea y pulsa `Cmd/Ctrl + Enter` para enviar (pulsa `Tab` dentro del panel para ajustar rápidamente la primera sugerencia).
- **Copia en un clic**: copia al portapapeles para editarlo manualmente.
- **Selector de hilos y panel de ajustes**: configura la predicción automática, el mantenimiento combinado de títulos, el efecto vidrio esmerilado, el soporte CLI, el idioma de la interfaz, el modelo, el intervalo de actualización de cuota, los atajos globales y la cantidad de sugerencias (`1–3`).

### 3. Ventana flotante dual nativa de macOS (`NextPrompt.app`)
Diseñada con una estética de cristal gris índigo plano alineada con la barra lateral Overview de Antigravity y paneles que no roban el foco (`NonActivatingPanel`), compuesta por dos ventanas con posición independiente:
- **Mascota de escritorio pixelada sin bordes**: incluye 4 mascotas pixeladas seleccionables (Cangrejo de Fuego, Gato Púrpura, Dragón Blanco y Ballena Azul) con múltiples poses animadas. Haz clic derecho para cambiar de mascota, previsualizar poses o salir; muestra una burbuja de estado de 3 segundos sobre la mascota al cambiar de estado; haz clic para desplegar/plegar el panel o arrastra para acoplar o guardar su posición.
- **Panel flotante de sugerencias independiente**:
  - **Barra de herramientas superior**: a la izquierda muestra el mini logotipo sincronizado con el estado, navegación atrás/adelante por el historial, indicador persistente de página (p. ej. `1/4`) y botón de limpieza; a la derecha ofrece alerta de permiso de Accesibilidad (cuando falta), pausar/reanudar, regenerar, modo compacto, cambio de tema, diseño horizontal/vertical, fijar siempre encima, bloqueo de arrastre, vista de ajustes, minimizar y cerrar.
  - **Lista de historial de conversaciones**: agrupa sesiones por `APP / CLI / IDE` con marcas de tiempo relativas o de reloj (p. ej. `Ahora mismo`, `Hace 2 min`, `21:47`). Mantiene el título original resaltado en naranja negrita mientras genera, muestra botones de reintento/eliminación si falla y filtra automáticamente los hilos de subagentes.
  - **Interacciones rápidas**: haz clic en el cuerpo de la tarjeta para rellenar el cuadro de entrada; pasa el cursor sobre prompts largos truncados para ver el texto completo en un tooltip multilínea; usa los botones derechos para rellenar y enviar (`Cmd+V` + `Return`) o copiar. Al enviar, el panel se pliega suavemente; al copiar o solo rellenar permanece abierto; las sugerencias recién generadas despliegan automáticamente el panel y cambian al último hilo.
  - **Vista de ajustes integrada**: configura el idioma de la interfaz, cantidad de sugerencias, modelo de predicción, intervalo de actualización de cuota, sincronización con la conversación APP activa, desenfoque de cristal y opacidad en tiempo real, escala de interfaz (`80%–120%`), estado de instalación del complemento de Antigravity, limpieza del historial, grabación de atajos globales personalizados y versión actual en la parte inferior.
  - **Distribución independiente e instalación sin conexión en un clic**: empaqueta un `plugin-bundle` sin `node_modules` (con `dist/mcp-server.mjs` y `dist/panel.html` en archivo único) dentro de `NextPrompt.app/Contents/Resources/`. Si ejecutas `NextPrompt.app` sin el complemento instalado, tanto la ventana flotante como los ajustes ofrecen instalarlo sin conexión en `~/.gemini/config/plugins/next-prompt` con un clic (resolviendo automáticamente una ruta absoluta estable de `node` en `mcp_config.json`).

#### Atajos globales (ventana flotante de macOS)

La ventana flotante usa Quartz `CGEvent.tapCreate` para distinguir entre la tecla hardware `Command` izquierda y derecha. Todos los valores predeterminados pueden personalizarse mediante grabación directa en los ajustes. Por defecto, `1 / 2 / 3` aceptan **tanto `Command` izquierdo como derecho**, mientras que los atajos de control solo interceptan **`Command` derecho**, dejando intactos los atajos habituales con `Command` izquierdo (`A / C / I / R / H`):

| Atajo | Command activo | Acción | Comportamiento del lado no interceptado |
| :--- | :--- | :--- | :--- |
| `Cmd + 1 / 2 / 3` | **`Command` izq. o der.** | Rellenar sugerencia `1 / 2 / 3` (mantiene abierta la ventana, no envía) | — |
| `Cmd der. + A / C / I` | Solo `Command` derecho | Cambiar a la pestaña `APP / CLI / IDE` (se despliega si estaba plegada) | `Cmd izq. + A / C / I` sin cambios |
| `Cmd der. + ← / →` | Solo `Command` derecho | Navegar al historial más antiguo / reciente de la pestaña actual | `Cmd izq. + ← / →` inicio/fin de línea |
| `Cmd der. + Delete (⌫)` | Solo `Command` derecho | Abrir burbuja de confirmación para vaciar el historial de la pestaña | `Cmd izq. + ⌫` borrar línea |
| `Cmd der. + P` | Solo `Command` derecho | Pausar / reanudar la predicción automática en segundo plano | `Cmd izq. + P` imprimir / paleta de comandos |
| `Cmd der. + R` | Solo `Command` derecho | Regenerar sugerencias para la conversación actual | `Cmd izq. + R` recargar |
| `Cmd der. + M` | Solo `Command` derecho | Alternar modo compacto (1 elemento / lista completa) | `Cmd izq. + M` minimizar |
| `Cmd der. + L` | Solo `Command` derecho | Alternar diseño horizontal / vertical | `Cmd izq. + L` enfocar barra de direcciones |
| `Cmd der. + D` | Solo `Command` derecho | Rotar apariencia (Sistema / Claro / Oscuro) | `Cmd izq. + D` marcador / multicursor |
| `Cmd der. + T` | Solo `Command` derecho | Alternar fijar siempre encima (todos los escritorios / seguir a Antigravity) | `Cmd izq. + T` nueva pestaña |
| `Cmd der. + H` | Solo `Command` derecho | Plegar / desplegar la ventana flotante | `Cmd izq. + H` ocultar aplicación |

> Nota: `×` (cerrar la ventana flotante) no tiene atajo global de forma intencional para evitar cierres accidentales.

> Consejos:
> - La interceptación global de teclas requiere permiso de **Accesibilidad** (y en algunas versiones de macOS, **Monitoreo de entrada** para taps `.keyDown` activos). Accesibilidad surte efecto al instante sin reiniciar; tras conceder Monitoreo de entrada es necesario reiniciar la ventana flotante una vez.
> - Al rellenar, espera a que se suelte la tecla física `Command` (hasta `250ms`) para no interferir con `Cmd+A / Cmd+V`, y descarta eventos de repetición al mantener pulsada una tecla.

### 4. Interfaz multilingüe (8 idiomas)
- Compatible con 8 idiomas en la ventana flotante de macOS, el panel lateral MCP App, la CLI y la TUI de `tmux`: **inglés (`en`), chino simplificado (`zh-CN`), chino tradicional (`zh-TW`), japonés (`ja`), coreano (`ko`), español (`es`), francés (`fr`) y alemán (`de`)**.
- Usa `language: "auto"` por defecto para detectar automáticamente el idioma del sistema (con respaldo en inglés si no coincide), y permite cambiar en caliente sin reiniciar desde el panel lateral, los ajustes de la ventana flotante de macOS, la CLI (`config --language <código>`) o pulsando `L` en la TUI de `tmux`.

## Requisitos e instalación

Requisitos:
- **Node.js `>= 22.13.0`** (`node:sqlite` integrado sin flags para filtrado de subagentes, comprobación de duplicados, detección de IDE y limpieza de sesiones temporales)
- **Plataforma**: entornos macOS / shell POSIX (macOS 12.0+ Universal para la ventana flotante nativa)
- **`agy` CLI** autenticado y Antigravity
- Compilar la ventana flotante de macOS desde el código fuente requiere Xcode Command Line Tools (`/usr/bin/swiftc`, `/usr/bin/codesign`)

### Opción A: Paquetes sin conexión precompilados (recomendado)

Descarga desde [GitHub Releases](https://github.com/wchaojie/NextPrompt/releases):

- **macOS (Apple Silicon e Intel Universal)**:
  1. Descarga `NextPrompt-v0.2.0-macos-universal.dmg` (o `.zip`) y arrastra `NextPrompt.app` a `/Applications`.
  2. Como la compilación de código abierto no está notarizada por Apple, elimina el atributo de cuarentena en el primer inicio si Gatekeeper la bloquea:
     ```bash
     xattr -dr com.apple.quarantine /Applications/NextPrompt.app
     open /Applications/NextPrompt.app
     ```
  3. Haz clic en **Instalación en un clic** dentro de la ventana flotante para desplegar el complemento integrado sin `node_modules` en `~/.gemini/config/plugins/next-prompt`, y luego recarga o reinicia Antigravity.

- **Linux / Debian (`tmux`) o despliegue manual sin conexión**:
  ```bash
  mkdir -p ~/.gemini/config/plugins
  tar -xzf NextPrompt-plugin-v0.2.0.tar.gz -C ~/.gemini/config/plugins
  node ~/.gemini/config/plugins/next-prompt/src/cli.mjs doctor
  ```

### Opción B: Compilar desde el código fuente

```bash
git clone git@github.com:wchaojie/NextPrompt.git
cd NextPrompt
npm install
npm run build:ui
npm run build:overlay   # Solo macOS; instala en /Applications/NextPrompt.app con plugin-bundle integrado
```

Instala el complemento en el directorio global de Antigravity (elige una opción):

```bash
# Método 1: Instalación por CLI
agy plugin install .
# Método 2: Copiar el directorio completo (incluidos dist/ y node_modules/)
cp -R . ~/.gemini/config/plugins/next-prompt
# Método 3 (macOS recomendado): Abre /Applications/NextPrompt.app y pulsa Instalación en un clic (sin node_modules)
```

### Nota sobre la ruta de Node (usuarios de `fnm` / `nvm`)

Los procesos GUI de Antigravity pueden no heredar las rutas de `fnm` / `nvm` inicializadas por la shell. Si el servidor MCP no arranca, sustituye `"command": "node"` en el `mcp_config.json` instalado por una ruta absoluta estable de `node` (por ejemplo `~/.local/share/fnm/aliases/default/bin/node`, evitando rutas temporales multishell). La instalación en un clic en macOS realiza este ajuste automáticamente.

### Permiso de Accesibilidad en macOS (rellenar / envío automático)

1. Sin permiso, hacer clic en una sugerencia recurre de forma segura a copiar al portapapeles y aparece un escudo naranja en la barra superior.
2. Añade y habilita `/Applications/NextPrompt.app` en **Ajustes del Sistema → Privacidad y seguridad → Accesibilidad** (y **Monitoreo de entrada** si es necesario para los atajos globales).
3. `overlay/build.mjs` prioriza automáticamente un certificado local fijo llamado `"NextPrompt Local Code Signing"` (o `OVERLAY_CODESIGN_IDENTITY`) para conservar los permisos tras recompilar; si no existe, usa firma ad-hoc.

## Comandos CLI habituales

Punto de entrada unificado: `src/cli.mjs` (`src/hook.mjs` mantiene compatibilidad hacia atrás para todos los subcomandos heredados):

```bash
node ./src/cli.mjs doctor               # Comprobar entorno (sqliteOk, restos heredados), configuración, tmux y ventana flotante
node ./src/cli.mjs status               # Mostrar conversaciones recientes, predicciones y títulos rastreados
node ./src/cli.mjs suggest <CID> --force # Forzar la regeneración de sugerencias para una conversación
node ./src/cli.mjs config --overlay false  # Desactivar la ventana flotante en Linux/Debian sin entorno gráfico
node ./src/cli.mjs config --language es # Cambiar idioma de interfaz (auto|zh-CN|zh-TW|en|ja|ko|es|fr|de)
node ./src/cli.mjs tui                  # Iniciar la TUI complementaria de terminal (división persistente)
node ./src/cli.mjs tui --popup --pane %3 # Iniciar la TUI en ventana emergente tmux vinculada al panel destino
node ./src/cli.mjs inject 1 --pane %3   # Rellenar la sugerencia #1 en el panel tmux destino (añade --send para enviar)
node ./src/cli.mjs overlay start        # Iniciar la ventana flotante nativa de macOS
node ./src/cli.mjs overlay stop         # Detener la ventana flotante nativa de macOS
node ./src/cli.mjs overlay status       # Consultar el estado del proceso flotante

# Gestión del nombrado automático (también invocable mediante la Skill integrada skills/agy-title)
node ./src/cli.mjs title status         # Ver configuración de títulos, conteo rastreado y últimos 5 registros de auditoría
node ./src/cli.mjs title usage          # Resumir el uso de modelos ligeros en los últimos 30 días por total, modelo y uso
node ./src/cli.mjs title rename         # Previsualizar nuevo título para el hilo actual (añade --apply para aplicarlo)
node ./src/cli.mjs title lock           # Fijar el título del hilo actual (unlock para desbloquear)
node ./src/cli.mjs title pause          # Pausar el nombrado automático globalmente (resume conserva la preferencia CLI)
node ./src/cli.mjs title configure --model gemini-4-carbon-low --no-enable-cli
```

### TUI complementaria para `tmux` en Linux / Debian

Ideal para servidores Debian / Linux sin escritorio o flujos por SSH (sin dependencias de compilación nativa):

1. Activa la predicción CLI y desactiva la ventana flotante de macOS:
   ```bash
   node ~/.gemini/config/plugins/next-prompt/src/cli.mjs config --overlay false
   ```
2. Usa un panel dividido persistente o atajos en `~/.tmux.conf` (`tmux >= 3.2` para popup):
   ```bash
   # División inferior persistente
   tmux split-window -v -l 8 "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs tui --pane #{pane_id}"
   ```
   ```tmux
   # Popup sin ocupar pantalla e inyección sin cambiar de foco
   bind-key -n M-p display-popup -E -w 75% -h 45% "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs tui --popup --pane #{pane_id}"
   bind-key -n M-1 run-shell "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs inject 1 --pane #{pane_id}"
   bind-key -n M-2 run-shell "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs inject 2 --pane #{pane_id}"
   bind-key -n M-3 run-shell "node ~/.gemini/config/plugins/next-prompt/src/cli.mjs inject 3 --pane #{pane_id}"
   ```
   - **Cambio de idioma**: pulsa `L` dentro de la TUI para alternar entre los idiomas compatibles.
   - **Protección y respaldo**: antes de inyectar verifica que el panel destino esté activo y ejecute `agy` (ampliable con `AGY_NEXT_PROMPT_TMUX_ALLOWED_CMDS` u omisible con `--force-pane`); en caso contrario recurre limpiamente a OSC 52 (funciona sobre SSH) o a `wl-copy`/`xclip`.

## Estructura de directorios

```text
NextPrompt/
├── LICENSE                 # Licencia GNU GPL-3.0
├── README.md               # Documentación predeterminada (inglés)
├── README.zh-CN.md         # Documentación en chino simplificado
├── README.zh-TW.md         # Documentación en chino tradicional
├── README.ja.md            # Documentación en japonés
├── README.ko.md            # Documentación en coreano
├── README.es.md            # Documentación en español
├── README.fr.md            # Documentación en francés
├── README.de.md            # Documentación en alemán
├── plugin.json             # Manifiesto del complemento
├── hooks.json              # Configuración del hook de ciclo de vida Stop
├── mcp_config.json         # Configuración del servidor MCP (next-prompt_next_prompt)
├── package.json            # Dependencias y scripts de compilación y pruebas
├── assets/logo.png         # Icono del complemento
├── locales/                # Diccionarios JSON unificados para 8 idiomas (zh-CN/zh-TW/en/ja/ko/es/fr/de)
├── prompts/
│   ├── combined.md         # Reglas de predicción combinada de título + siguiente prompt
│   ├── suggest.md          # Reglas de predicción solo de sugerencias
│   └── naming.md           # Reglas de nombrado solo de título
├── skills/
│   └── agy-title/          # Skill integrada de gestión de nombrado automático
├── src/
│   ├── config.mjs          # Configuración plana unificada, sincronización selectiva y lista de modelos
│   ├── i18n.mjs            # Motor de detección de idioma, respaldo y traducción
│   ├── migration.mjs       # Migración idempotente segura y transición desde agy-title heredado
│   ├── usage-ledger.mjs    # Registro de uso de modelos ligeros
│   ├── hook.mjs            # Hook Stop, enrutador de 3 modos, worker en segundo plano y CLI heredada
│   ├── cli.mjs             # Punto de entrada CLI unificado (incluye subcomandos title)
│   ├── predictor.mjs       # Ejecutor aislado de agy CLI (3 modos + respaldo independiente)
│   ├── title-sync.mjs      # Motor de títulos, aislamiento en title_states/ y escritura de doble canal
│   ├── storage.mjs         # Índice de hilos (hasta 20), bloqueos de archivo y persistencia atómica
│   ├── transcript.mjs      # Análisis de transcript.jsonl, huellas deduplicadas y filtro de subagentes
│   ├── overlay.mjs         # Gestor del ciclo de vida del proceso flotante de macOS
│   ├── tmux.mjs            # Inyección segura en tmux para Linux/Debian y respaldo de portapapeles
│   ├── tui.mjs             # TUI complementaria de terminal (división / popup)
│   └── mcp-server.mjs      # Servidor MCP stdio y alojamiento de recursos ui://
├── ui/
│   ├── build.mjs           # Empaquetador esbuild en archivo único -> dist/panel.html
│   └── src/                # Frontend del panel lateral MCP App (HTML/CSS/TS, con i18n)
├── overlay/
│   ├── build.mjs           # Compilador Swift, empaquetador offline plugin-bundle y firma -> NextPrompt.app
│   ├── assets/             # AppIcon.icns de las 4 mascotas y recursos de logotipo
│   └── src/                # Ventana flotante dual nativa de macOS (main.swift + Core/ incl. I18n y PluginInstaller + Views/ + Controller/)
└── tests/
    ├── backend.test.mjs        # Pruebas del flujo backend, sincronización flotante y protocolo MCP stdio
    ├── i18n.test.mjs           # Pruebas de paridad de claves en 8 idiomas, escaneo estático, respaldo e i18n UI/TUI
    ├── title-engine.test.mjs   # Pruebas del motor de títulos, 3 modos, migración y filtro de subagentes
    ├── tui-tmux.test.mjs       # Pruebas de la TUI de terminal e inyección segura en tmux
    └── usage-ledger.test.mjs   # Pruebas de registro y agregación del historial de uso
```

## Desarrollo y pruebas

```bash
npm run build:ui
npm run build:overlay
npm test
```

Las pruebas establecen automáticamente `AGY_NEXT_PROMPT_DISABLE_OVERLAY=1` para no abrir ventanas flotantes reales durante la ejecución. La configuración y la caché en tiempo de ejecución se guardan en `~/.gemini/antigravity/plugin_data/next-prompt/`.

## Licencia y agradecimientos

- Distribuido bajo la licencia [GNU General Public License v3.0](./LICENSE) (GPL-3.0).
- Los sprites pixelados y animaciones de las 4 mascotas de la ventana flotante de macOS están adaptados de [RMvdesi/obsidian-prism](https://github.com/RMvdesi/obsidian-prism) (GPL-3.0).
