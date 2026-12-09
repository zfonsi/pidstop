# Portier

Deine Dev-Prozesse im Griff – als **Menüleisten-App** und als **Live-TUI im Terminal**.

Portier findet alle laufenden Dev-Server, Watcher, Datenbanken und Tunnel, fasst sie zu Prozessbäumen
zusammen (z. B. `pnpm dev` → vite + API + redis + mongo + minio = **ein** Eintrag mit allen Ports) und
gruppiert sie nach **Git-Repo bzw. Worktree** inkl. Branch.

- 🔍 Ports, Ordner, Worktree/Branch, Laufzeit, RAM, CPU, wer's gestartet hat (iTerm, VS Code Terminal, Claude Code …)
- ⚠️ **verwaist**-Markierung für Prozesse, deren Terminal längst zu ist
- 🧑‍💻 Worktree mit einem Klick in VS Code (`code .`), iTerm oder Finder öffnen
- 🔁 Neustart (gleicher Ordner, gleiche Umgebungsvariablen) – im Hintergrund mit Log oder sichtbar im Terminal
- ⏹ Ganzen Prozessbaum beenden (SIGTERM, nach 3 s SIGKILL) – oder nur einzelne Unterprozesse
- 🌐 Port-Chips: Klick öffnet `http://localhost:PORT`, bei DBs wird `localhost:PORT` kopiert

Keine externen Abhängigkeiten: nur Swift, SwiftUI, AppKit und die macOS-Kernel-API `libproc`.

## Installieren

```bash
./scripts/build.sh --install
```

Baut `Portier.app`, kopiert sie nach `~/Applications`, legt den `portier`-Befehl an
(`/opt/homebrew/bin`, `/usr/local/bin` oder `~/.local/bin`) und startet die App.
„Beim Login starten“ gibt's in den Einstellungen (Zahnrad im Popover).

## Terminal

```bash
portier                     # Live-TUI (? zeigt alle Shortcuts)
portier ls [--json]         # Liste nach Projekt/Worktree
portier kill 3000           # Prozessbaum hinter Port 3000 beenden (--only: nur der eine Prozess)
portier restart 5173        # neu starten (--terminal: sichtbar im Terminal)
portier code 9002           # Worktree hinter Port 9002 im Editor öffnen
portier open 9002           # http://localhost:9002 öffnen
```

TUI-Shortcuts: `↑↓`/`jk` wählen · `⏎` auf/zu · `o` Browser · `1-9` n-ter Port · `e` Editor · `t` Terminal ·
`r` Neustart · `R` Neustart im Terminal · `x` beenden · `X` alle beenden · `/` Suche · `a` weitere Listener · `q` Ende.
Maus (Klick, Scrollrad) funktioniert auch.

## Wie es funktioniert

| Datei | Zweck |
| --- | --- |
| `Core/LibProc.swift` | `proc_pidinfo`, `proc_pidfdinfo`, `KERN_PROCARGS2`: PIDs, Ordner, Ports, argv/env, RAM/CPU |
| `Core/Classifier.swift` | Heuristik: was ist ein Dev-Prozess, Labels (`pnpm dev`, `vite --host`), Framework-Tags |
| `Core/ProcessScanner.swift` | Prozessbäume bauen, Starter erkennen, nach Worktree gruppieren |
| `Core/GitResolver.swift` | `.git` (Ordner oder Worktree-Datei) lesen → Repo, Worktree, Branch – ohne `git`-Aufruf |
| `Core/ProcessActions.swift` | Beenden, Neustart (`posix_spawn` mit eigener Session + Log), Editor/Terminal/Browser öffnen |
| `App/`, `UI/` | Menüleisten-Item, Popover (SwiftUI) |
| `CLI/` | `portier`-Befehl und TUI (ANSI + termios, ohne Libraries) |

Logs von neu gestarteten Prozessen: `~/Library/Logs/Portier/`.

### Dev-Helfer

```bash
swift build && .build/debug/Portier --dump               # Scan-Ergebnis als Text
.build/debug/Portier --app --window                       # Popover zusätzlich als Fenster
.build/debug/Portier --app --snapshot /tmp/ui.png [--expand-first|--settings|--search foo]
```
