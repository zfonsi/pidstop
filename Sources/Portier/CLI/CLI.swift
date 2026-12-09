import AppKit
import Darwin
import Foundation

/// `portier` command line: TUI by default, plus a few quick subcommands for scripting.
enum CLI {
    static let commands: Set<String> = ["tui", "ls", "list", "kill", "restart", "open", "code", "edit", "app", "help", "-h", "--help", "version", "--version"]

    static func run(_ args: [String]) -> Int32 {
        let rest = Array(args.dropFirst())
        switch args.first {
        case nil, "tui": return TUI().run()
        case "ls", "list": return list(json: rest.contains("--json"))
        case "kill": return kill(rest)
        case "restart": return restart(rest)
        case "open": return open(rest)
        case "code", "edit": return edit(rest)
        case "app":
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "dev.portier.menubar") {
                NSWorkspace.shared.openApplication(at: url, configuration: .init())
                Thread.sleep(forTimeInterval: 0.5)
                return 0
            }
            err("Portier.app ist nicht installiert (./scripts/build.sh --install)")
            return 1
        case "version", "--version":
            print("portier \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev")")
            return 0
        default:
            usage()
            return args.first.map { ["help", "-h", "--help"].contains($0) } == true ? 0 : 1
        }
    }

    // MARK: Subcommands

    private static func scan() -> Snapshot {
        let scanner = ProcessScanner()
        return scanner.scan(options: Settings.scanOptions())
    }

    private static func list(json: Bool) -> Int32 {
        let snap = scan()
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
                            "memoryBytes": t.residentBytes, "tags": t.tags,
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
        guard let target = rest.first(where: { !$0.hasPrefix("--") }) else {
            err("Verwendung: portier \(verb) <port|pid>")
            return nil
        }
        let snap = scan()
        guard let hit = snap.task(for: target) else {
            err("Nichts gefunden für \(target) – `portier ls` zeigt alle Ports & PIDs")
            return nil
        }
        return (snap, hit.task, hit.member)
    }

    private static func kill(_ rest: [String]) -> Int32 {
        guard let (_, task, member) = resolve(rest, verb: "kill") else { return 1 }
        if rest.contains("--only"), let member {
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
            if rest.contains("--terminal") {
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
            err("Verwendung: portier open <port>")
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
        print("""
        portier – deine Dev-Prozesse im Griff

          portier                     Live-TUI (Pfeiltasten, ? für alle Shortcuts)
          portier ls [--json]         alle Dev-Prozesse nach Projekt/Worktree
          portier kill <port|pid>     ganzen Prozessbaum beenden (--only: nur diesen Prozess)
          portier restart <port|pid>  neu starten (--terminal: sichtbar im Terminal)
          portier code <port|pid>     Worktree im Editor öffnen
          portier open <port>         http://localhost:<port> öffnen
          portier app                 Menüleisten-App starten
        """)
    }
}
