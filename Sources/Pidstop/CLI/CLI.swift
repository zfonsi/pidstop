import AppKit
import Darwin
import Foundation

/// `pid` command line: TUI by default, plus a few quick subcommands for scripting.
enum CLI {
    /// Long names plus one-letter shortcuts: `pid k 3000`, `pid r 5173 -t`, `pid o 9002`.
    static let aliases: [String: String] = [
        "l": "ls", "list": "ls", "k": "kill", "r": "restart", "o": "open",
        "c": "code", "e": "code", "edit": "code", "a": "app", "-v": "version", "--version": "version",
        "-h": "help", "--help": "help",
    ]
    static let commands: Set<String> = Set(["tui", "ls", "kill", "restart", "open", "code", "app", "help", "version"])
        .union(aliases.keys)

    static func run(_ args: [String]) -> Int32 {
        let rest = Array(args.dropFirst())
        let command = args.first.map { aliases[$0] ?? $0 }
        switch command {
        case nil, "tui": return TUI().run()
        case "ls": return list(json: rest.contains("--json"))
        case "kill": return kill(rest)
        case "restart": return restart(rest)
        case "open": return open(rest)
        case "code": return edit(rest)
        case "app":
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "dev.pidstop.menubar") {
                NSWorkspace.shared.openApplication(at: url, configuration: .init())
                Thread.sleep(forTimeInterval: 0.5)
                return 0
            }
            err("Pidstop.app ist nicht installiert (./scripts/build.sh --install)")
            return 1
        case "version":
            print("pidstop \(appVersion)")
            return 0
        default:
            usage()
            return command == "help" ? 0 : 1
        }
    }

    /// Version from the app bundle, even when started through the `pid` symlink.
    private static var appVersion: String {
        let exe = URL(fileURLWithPath: LibProc.executablePath(getpid()))
        let plist = exe.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Info.plist")
        return NSDictionary(contentsOf: plist)?["CFBundleShortVersionString"] as? String ?? "dev"
    }

    // MARK: Subcommands

    private static func scan() -> Snapshot {
        let scanner = ProcessScanner()
        return scanner.scan(options: Settings.scanOptions())
    }

    private static func list(json: Bool) -> Int32 {
        var snap = scan()
        snap.groups = snap.groups.sorted(by: Settings.groupSort)
        if json {
            let groups: [[String: Any]] = snap.groups.map { g in
                [
                    "project": g.title, "path": g.path, "branch": g.branch ?? NSNull(), "worktree": g.isWorktree,
                    "tasks": g.tasks.map { t in
                        [
                            "label": t.label, "pid": Int(t.pid), "command": t.root.commandLine, "cwd": t.cwd,
                            "ports": t.ports.map { ["port": Int($0.port), "pid": Int($0.pid), "owner": $0.ownerLabel] },
                            "startedAt": ISO8601DateFormatter().string(from: t.root.startTime),
                            "launcher": Format.launcher(t.launcher), "processes": t.processCount,
                            "memoryBytes": t.residentBytes, "tags": t.tags, "output": t.logPath ?? NSNull(),
                        ] as [String: Any]
                    },
                ]
            }
            if let data = try? JSONSerialization.data(withJSONObject: groups, options: [.prettyPrinted, .sortedKeys]) {
                FileHandle.standardOutput.write(data)
                print("")
            }
            return 0
        }

        let color = isatty(STDOUT_FILENO) != 0
        func c(_ code: Int, _ s: String, bold: Bool = false) -> String {
            color ? "\u{1b}[\(bold ? "1;" : "")38;5;\(code)m\(s)\u{1b}[0m" : s
        }
        if snap.groups.isEmpty { print(c(Pal.green, "✓ Keine Dev-Prozesse")); return 0 }
        for g in snap.groups {
            var head = c(255, g.title, bold: true)
            if let b = g.branch { head += "  " + c(g.isWorktree ? Pal.teal : Pal.blue, "⎇ " + b) }
            if !g.isMisc { head += "  " + c(Pal.dim, Format.abbreviate(g.path)) }
            print(head)
            for t in g.tasks {
                let ports = t.ports.map { c(Pal.blue, ":\($0.port)", bold: true) }.joined(separator: " ")
                let meta = c(Pal.dim, "pid \(t.pid) · \(Format.uptime(since: t.root.startTime)) · \(Format.bytes(t.residentBytes)) · \(Format.launcher(t.launcher))")
                print("  ● \(t.label)  \(ports)  \(meta)")
            }
            print("")
        }
        return 0
    }

    private static func resolve(_ rest: [String], verb: String) -> (Snapshot, DevTask, ProcInfo?)? {
        guard let target = rest.first(where: { !$0.hasPrefix("-") }) else {
            err("Verwendung: pid \(verb) <port|pid>")
            return nil
        }
        let snap = scan()
        guard let hit = snap.task(for: target) else {
            err("Nichts gefunden für \(target) – `pid ls` zeigt alle Ports & PIDs")
            return nil
        }
        return (snap, hit.task, hit.member)
    }

    private static func kill(_ rest: [String]) -> Int32 {
        guard let (_, task, member) = resolve(rest, verb: "kill") else { return 1 }
        if rest.contains("--only") || rest.contains("-o"), let member {
            let left = ProcessActions.terminate(root: member.pid)
            print(left.isEmpty ? "✓ \(Classifier.label(for: member)) (PID \(member.pid)) beendet" : "✗ läuft noch: \(left)")
            return left.isEmpty ? 0 : 1
        }
        let left = ProcessActions.terminate(root: task.pid, knownMembers: task.memberPids)
        if left.isEmpty {
            print("✓ \(task.label) beendet (\(Format.processes(task.processCount)), \(Format.abbreviate(task.cwd)))")
            return 0
        }
        err("✗ läuft noch: \(left.map(String.init).joined(separator: ", "))")
        return 1
    }

    private static func restart(_ rest: [String]) -> Int32 {
        guard let (_, task, _) = resolve(rest, verb: "restart") else { return 1 }
        do {
            if rest.contains("--terminal") || rest.contains("-t") {
                try ProcessActions.restartInTerminal(task, terminalBundleID: Settings.terminalBundleID)
                print("✓ \(task.label) läuft jetzt im Terminal")
            } else {
                let pid = try ProcessActions.restartInBackground(task)
                print("✓ \(task.label) neu gestartet (PID \(pid)) – Log: \(Format.abbreviate(ManagedLaunches.all()[pid]?.logPath ?? ""))")
            }
            Thread.sleep(forTimeInterval: 0.3)
            return 0
        } catch {
            err("✗ \(error.localizedDescription)")
            return 1
        }
    }

    private static func open(_ rest: [String]) -> Int32 {
        guard let target = rest.first, let port = UInt16(target.trimmingCharacters(in: CharacterSet(charactersIn: ":"))) else {
            err("Verwendung: pid open <port>")
            return 1
        }
        ProcessActions.openInBrowser(port: port)
        Thread.sleep(forTimeInterval: 0.3)
        return 0
    }

    private static func edit(_ rest: [String]) -> Int32 {
        guard let (snap, task, _) = resolve(rest, verb: "code") else { return 1 }
        let group = snap.groups.first { $0.tasks.contains { $0.id == task.id } }
        let folder = (group?.isMisc == false ? group?.path : nil) ?? task.cwd
        do {
            try ProcessActions.openInEditor(folder, bundleID: Settings.editorBundleID)
            print("✓ \(Format.abbreviate(folder)) in \(AppCatalog.name(for: Settings.editorBundleID)) geöffnet")
            Thread.sleep(forTimeInterval: 0.5)
            return 0
        } catch {
            err("✗ \(error.localizedDescription)")
            return 1
        }
    }

    // MARK: Output

    private static func err(_ s: String) {
        FileHandle.standardError.write(Data((s + "\n").utf8))
    }

    private static func usage() {
        let tty = isatty(STDOUT_FILENO) != 0
        func b(_ s: String) -> String { tty ? "\u{1b}[1m\(s)\u{1b}[0m" : s }
        func d(_ s: String) -> String { tty ? "\u{1b}[38;5;\(Pal.dim)m\(s)\u{1b}[0m" : s }
        func a(_ s: String) -> String { tty ? "\u{1b}[1;38;5;\(Pal.accent)m\(s)\u{1b}[0m" : s }
        let rows: [(String, String, String)] = [
            ("pid", "", "Live-TUI  (? zeigt alle Tasten)"),
            ("pid ls", "l", "alle Dev-Prozesse  --json"),
            ("pid kill <port|pid>", "k", "Prozessbaum beenden  -o nur dieser Prozess"),
            ("pid restart <port|pid>", "r", "neu starten  -t sichtbar im Terminal"),
            ("pid code <port|pid>", "c", "Worktree im Editor öffnen"),
            ("pid open <port>", "o", "localhost:<port> im Browser"),
            ("pid app", "a", "Menüleisten-App starten"),
        ]
        var out = "\n  " + a("◆ pidstop") + d("  Boxenstopp für deine Dev-Prozesse") + "\n\n"
        for (cmd, short, text) in rows {
            out += "  " + b(cmd.padding(toLength: 24, withPad: " ", startingAt: 0))
                + a(short.padding(toLength: 3, withPad: " ", startingAt: 0)) + d(text) + "\n"
        }
        out += "\n  " + d("z. B.") + "  pid k 3000   pid r 5173 -t   pid o 9002\n"
        print(out)
    }
}
