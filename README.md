# Pidstop

Keep your dev processes in check – as a **menu bar app** and as a **live TUI in your terminal**.
A pit stop for your PIDs: look in, clean up, restart, keep going.

![Pidstop in the menu bar](docs/popover.png)

Pidstop finds every running dev server, watcher, database and tunnel, folds them into process trees
(e.g. `pnpm dev` → next + postgres + redis = **one** entry with all its ports) and groups them
by **git repo or worktree**, branch included.

- 🔍 Ports, folder, worktree/branch, uptime, RAM, CPU, and who started it (iTerm, VS Code terminal, Claude Code …)
- ⚠️ **Orphaned** marker for processes whose terminal is long gone
- 🧑‍💻 Open a worktree in your editor, terminal or Finder with one click – [many editors and terminals](#editors-and-terminals)
- 🔁 Restart (same folder, same environment) – in the background with a log, or visibly in a terminal
- ⏹ Kill a whole process tree (SIGTERM, SIGKILL after 3 s) – or just single subprocesses
- 🌐 Port chips: click opens `http://localhost:PORT`; for databases `localhost:PORT` is copied
- ⌨️ Global hotkey **⌥⌘P** opens the popover from anywhere (configurable in settings)
- ⌨️ Fully keyboard-driven popover: `↓` selects, same keys as the TUI, `esc` closes
- 📜 Live output in the TUI (`l`) for every process that writes to a file – e.g. servers started by Claude Code
- 📈 System load in the TUI (`m`): CPU, GPU, memory, network and per-core history

No external dependencies: just Swift, SwiftUI, AppKit and the macOS kernel API `libproc`.

## Install

Requirements: macOS 14 or later and Swift 6 (Xcode or the Command Line Tools: `xcode-select --install`).

```bash
git clone https://github.com/zfonsi/pidstop.git
cd pidstop
./scripts/build.sh --install
```

This builds `Pidstop.app`, copies it to `~/Applications`, links the `pid` command
(into `/opt/homebrew/bin`, `/usr/local/bin` or `~/.local/bin`) and launches the app.
"Launch at login" lives in the settings (gear icon in the popover).

## Terminal

![TUI](docs/tui.png)

```bash
pid                 # live TUI (? shows all keys)
pid l   [--json]    # ls:      list by project/worktree
pid k 3000          # kill:    kill the process tree behind port 3000 (-o: only that one process)
pid r 5173 [-t]     # restart: restart it (-t: visibly in a terminal)
pid c 9002          # code:    open the worktree behind port 9002 in your editor
pid o 9002          # open:    open http://localhost:9002
```

TUI keys: `↑↓`/`jk` select · `⏎` expand/collapse · `o` browser · `1-9` nth port · `e` editor · `t` terminal ·
`r` restart · `R` restart in terminal · `x` kill · `X` kill all · `l` output · `,` settings ·
`z` collapse/expand all projects · `Tab`/`⇧Tab` next/previous project · `s` sort (A–Z, Z–A, longest running, newest) ·
`m` system load · `/` search · `a` other listeners · `q` quit.

The sort order is shared by the TUI, the popover and `pid l`. Mouse clicks and the scroll wheel work too.

### Settings in the TUI

`,` opens the settings: editor, terminal, sort order, other listeners and helper processes (`← →` to change),
plus every hidden command – `⏎` unhides the selected one. The TUI and the menu bar app share their settings;
a change in one shows up in the other on its next refresh.

### Editors and terminals

Pidstop lists the ones you have installed; pick them in the settings (popover gear or `,` in the TUI).

- **Editors:** VS Code (+ Insiders), Cursor, Windsurf, Zed, VSCodium, Sublime Text, every JetBrains IDE
  (WebStorm, IntelliJ IDEA, PyCharm, GoLand, PhpStorm, RubyMine, CLion, Rider, RustRover – EAP and Toolbox
  builds too), Android Studio, Xcode, Nova, BBEdit, TextMate, MacVim, Emacs, VS Code forks like Trae or Kiro –
  and terminal editors (Neovim, Helix, Vim), which open in your terminal.
- **Terminals:** Terminal, iTerm, Ghostty, Warp, WezTerm, kitty, Alacritty. Warp can open folders but takes no
  commands from other apps, so with Warp a restart in the terminal (`R`) and `l` → `o` open in Terminal.

They are also recognized as launchers ("started in the WebStorm terminal", "started in Ghostty").

### Watching output

`l` shows the selected process's output live, with colors and scrollback (`↑↓`, `G` jumps to the end,
`o` opens it with `tail -F` in a terminal). This works for anything whose stdout goes to a file: servers started
by Claude Code, `nohup`, `cmd > dev.log` and everything Pidstop restarted. If a process runs directly in a
terminal window, macOS sends its output only there – Pidstop then offers to restart it with a log.

### Keyboard control in the popover

`↓` moves from the search field into the list, `↑↓` select, `← →` collapse/expand, `Tab`/`⇧Tab` jump to the
next/previous project. Then the same keys as in the TUI apply (`o`, `1-9`, `e`, `t`, `f`, `r`, `R`, `x`, `l`, `c`,
`p`, `z`, `s`, `/`, `,`). `x` asks first (`← →` select, `⏎` confirm), `esc` closes the popover.

### System load

`m` (or a click on the CPU chip in the top right) opens a window with CPU, GPU, memory and network, the history
of the last few minutes and a small graph per core – performance and efficiency cores separated, like the CPU
history in Activity Monitor. Sampled every second, no admin rights needed
(`host_processor_info`, `host_statistics64`, IOKit for the GPU).

![System load](docs/tui-system.png)

## How it works

| File | Purpose |
| --- | --- |
| `Core/LibProc.swift` | `proc_pidinfo`, `proc_pidfdinfo`, `KERN_PROCARGS2`: PIDs, folders, ports, argv/env, RAM/CPU |
| `Core/Classifier.swift` | Heuristics: what counts as a dev process, labels (`pnpm dev`, `vite --host`), framework tags |
| `Core/ProcessScanner.swift` | Builds process trees, detects who started them, groups by worktree |
| `Core/GitResolver.swift` | Reads `.git` (folder or worktree file) → repo, worktree, branch – without calling `git` |
| `Core/SystemStats.swift` | Per-core CPU, GPU (IOKit), memory like Activity Monitor, network |
| `Core/ProcessActions.swift` | Kill, restart (`posix_spawn` with its own session + log), open editor/terminal/browser |
| `Core/AppCatalog.swift` | Known editors and terminals, how each one opens a folder or runs a command |
| `App/`, `UI/` | Menu bar item, popover (SwiftUI) |
| `CLI/` | `pid` command and TUI (ANSI + termios, no libraries) |

Logs of restarted processes: `~/Library/Logs/Pidstop/`.

### Dev helpers

```bash
swift build && .build/debug/Pidstop --dump               # scan result as text
.build/debug/Pidstop --app --window                       # popover as an extra window
.build/debug/Pidstop --app --snapshot /tmp/ui.png [--expand-first|--settings|--search foo]
.build/debug/Pidstop --demo                               # TUI with made-up projects (also --app, l)
```

`--demo` shows made-up projects instead of your real processes – meant for screenshots. Kill and restart are
disabled while it is active.

## License

[MIT](LICENSE)
