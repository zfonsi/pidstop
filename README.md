# Pidstop

Deine Dev-Prozesse im Griff – als **Menüleisten-App** und als **Live-TUI im Terminal**.
Der Boxenstopp für deine PIDs: reinschauen, aufräumen, neu starten, weiterfahren.

![Pidstop in der Menüleiste](docs/popover.png)

Pidstop findet alle laufenden Dev-Server, Watcher, Datenbanken und Tunnel, fasst sie zu Prozessbäumen
zusammen (z. B. `pnpm dev` → vite + API + redis + mongo + minio = **ein** Eintrag mit allen Ports) und
gruppiert sie nach **Git-Repo bzw. Worktree** inkl. Branch.

- 🔍 Ports, Ordner, Worktree/Branch, Laufzeit, RAM, CPU, wer's gestartet hat (iTerm, VS Code Terminal, Claude Code …)
- ⚠️ **verwaist**-Markierung für Prozesse, deren Terminal längst zu ist
- 🧑‍💻 Worktree mit einem Klick in VS Code (`code .`), iTerm oder Finder öffnen
- 🔁 Neustart (gleicher Ordner, gleiche Umgebungsvariablen) – im Hintergrund mit Log oder sichtbar im Terminal
- ⏹ Ganzen Prozessbaum beenden (SIGTERM, nach 3 s SIGKILL) – oder nur einzelne Unterprozesse
- 🌐 Port-Chips: Klick öffnet `http://localhost:PORT`, bei DBs wird `localhost:PORT` kopiert
- ⌨️ Globaler Hotkey **⌥⌘P** öffnet das Popover von überall (in den Einstellungen änderbar)
- 📈 Systemauslastung in der TUI (`m`): CPU, GPU, Speicher, Netzwerk und Verlauf je Kern
- 📜 Live-Ausgabe in der TUI (`l`) für alle Prozesse, die in eine Datei schreiben – z. B. von Claude Code gestartete Server
- ⌨️ Popover komplett per Tastatur: `↓` wählt, dieselben Tasten wie in der TUI, `esc` schließt

Keine externen Abhängigkeiten: nur Swift, SwiftUI, AppKit und die macOS-Kernel-API `libproc`.

## Installieren

Voraussetzungen: macOS 14 oder neuer und Swift 6 (Xcode oder die Command Line Tools: `xcode-select --install`).

```bash
git clone https://github.com/zfonsi/pidstop.git
cd pidstop
./scripts/build.sh --install
```

Baut `Pidstop.app`, kopiert sie nach `~/Applications`, legt den `pid`-Befehl an
(`/opt/homebrew/bin`, `/usr/local/bin` oder `~/.local/bin`) und startet die App.
„Beim Login starten“ gibt's in den Einstellungen (Zahnrad im Popover).

## Terminal

![TUI](docs/tui.png)

```bash
pid                 # Live-TUI (? zeigt alle Tasten)
pid l   [--json]    # ls:      Liste nach Projekt/Worktree
pid k 3000          # kill:    Prozessbaum hinter Port 3000 beenden (-o: nur der eine Prozess)
pid r 5173 [-t]     # restart: neu starten (-t: sichtbar im Terminal)
pid c 9002          # code:    Worktree hinter Port 9002 im Editor öffnen
pid o 9002          # open:    http://localhost:9002 öffnen
```

TUI-Shortcuts: `↑↓`/`jk` wählen · `⏎` auf/zu · `o` Browser · `1-9` n-ter Port · `e` Editor · `t` Terminal ·
`r` Neustart · `R` Neustart im Terminal · `x` beenden · `X` alle beenden · `l` Ausgabe · `,` Einstellungen · `z` alle Projekte auf/zu ·
`Tab`/`⇧Tab` nächstes/voriges Projekt · `s` sortieren (A–Z, Z–A, Laufzeit, neueste) · `m` Systemauslastung · `/` Suche · `a` weitere Listener · `q` Ende.

Die Sortierung gilt für TUI, Popover und `pid l` gemeinsam.
Maus (Klick, Scrollrad) funktioniert auch.

### Einstellungen in der TUI

`,` öffnet die Einstellungen: Editor, Terminal, Sortierung, weitere Listener und Hilfsprozesse (`← →` ändern) sowie
alle ausgeblendeten Befehle – `⏎` blendet den gewählten wieder ein. TUI und Menüleisten-App teilen sich die
Einstellungen; was du in einem änderst, übernimmt das andere beim nächsten Aktualisieren.

### Ausgabe mitlesen

`l` zeigt die Ausgabe des gewählten Prozesses live, mit Farben, zum Zurückscrollen (`↑↓`, `G` springt ans Ende,
`o` öffnet sie mit `tail -F` im Terminal). Das klappt für alles, dessen stdout in eine Datei geht: von Claude Code
gestartete Server, `nohup`, `cmd > dev.log` und alles, was Pidstop neu gestartet hat. Läuft ein Prozess direkt in
einem Terminal-Fenster, gibt macOS die Ausgabe nur dorthin – dann bietet Pidstop an, ihn mit Log neu zu starten.

### Popover per Tastatur

`↓` springt aus der Suche in die Liste, `↑↓` wählen, `← →` klappen zu/auf, `Tab`/`⇧Tab` springt zum nächsten/vorigen Projekt.
Dann gelten dieselben Tasten wie in der TUI (`o`, `1-9`, `e`, `t`, `f`, `r`, `R`, `x`, `l`, `c`, `p`, `z`, `s`, `/`, `,`).
`x` fragt nach (`← →` wählen, `⏎` bestätigen), `esc` schließt das Popover.

### Systemauslastung

`m` (oder Klick auf die CPU-Anzeige oben rechts) öffnet ein Fenster mit CPU, GPU, Speicher und Netzwerk,
dem Verlauf der letzten Minuten und einem kleinen Graphen je Kern – Performance- und Effizienzkerne
getrennt, wie im CPU-Verlauf der Aktivitätsanzeige. Gemessen wird jede Sekunde, ohne Admin-Rechte
(`host_processor_info`, `host_statistics64`, IOKit für die GPU).

![Systemauslastung](docs/tui-system.png)

## Wie es funktioniert

| Datei | Zweck |
| --- | --- |
| `Core/LibProc.swift` | `proc_pidinfo`, `proc_pidfdinfo`, `KERN_PROCARGS2`: PIDs, Ordner, Ports, argv/env, RAM/CPU |
| `Core/Classifier.swift` | Heuristik: was ist ein Dev-Prozess, Labels (`pnpm dev`, `vite --host`), Framework-Tags |
| `Core/ProcessScanner.swift` | Prozessbäume bauen, Starter erkennen, nach Worktree gruppieren |
| `Core/GitResolver.swift` | `.git` (Ordner oder Worktree-Datei) lesen → Repo, Worktree, Branch – ohne `git`-Aufruf |
| `Core/SystemStats.swift` | CPU je Kern, GPU (IOKit), Speicher wie in der Aktivitätsanzeige, Netzwerk |
| `Core/ProcessActions.swift` | Beenden, Neustart (`posix_spawn` mit eigener Session + Log), Editor/Terminal/Browser öffnen |
| `App/`, `UI/` | Menüleisten-Item, Popover (SwiftUI) |
| `CLI/` | `pid`-Befehl und TUI (ANSI + termios, ohne Libraries) |

Logs von neu gestarteten Prozessen: `~/Library/Logs/Pidstop/`.

### Dev-Helfer

```bash
swift build && .build/debug/Pidstop --dump               # Scan-Ergebnis als Text
.build/debug/Pidstop --app --window                       # Popover zusätzlich als Fenster
.build/debug/Pidstop --app --snapshot /tmp/ui.png [--expand-first|--settings|--search foo]
.build/debug/Pidstop --demo                               # TUI mit erfundenen Projekten (auch --app, l)
```

`--demo` zeigt erfundene Projekte statt der echten Prozesse – gedacht für Screenshots. Beenden und Neustarten
sind dabei gesperrt.

## Lizenz

[MIT](LICENSE)
