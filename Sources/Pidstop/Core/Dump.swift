import Foundation

/// `Pidstop --dump` prints what the app would show — handy for debugging the heuristics from a terminal.
enum Dump {
    static func run() {
        let scanner = ProcessScanner()
        _ = scanner.scan(options: ScanOptions())
        Thread.sleep(forTimeInterval: 0.6)
        let snap = scanner.scan(options: ScanOptions())

        for g in snap.groups {
            var header = "▸ \(g.title)"
            if let b = g.branch { header += "  [\(b)]" }
            if g.isWorktree { header += "  (worktree \(g.worktreeName ?? ""))" }
            print(header)
            if !g.path.isEmpty { print("  \(Format.abbreviate(g.path))") }
            for t in g.tasks {
                let ports = t.ports.map { ":\($0.port)" }.joined(separator: " ")
                print("   • \(t.label)  \(ports)")
                print("     pid \(t.pid) · \(Format.uptime(since: t.root.startTime)) · \(Format.bytes(t.residentBytes)) · \(Format.cpu(t.cpuPercent)) · \(Format.processes(t.processCount)) · \(Format.launcher(t.launcher)) · \(t.tags.joined(separator: ", "))")
                for c in t.children {
                    let cp = c.uniquePorts.map { ":\($0)" }.joined(separator: " ")
                    print("       – \(Classifier.label(for: c)) \(cp) (pid \(c.pid))")
                }
            }
            print("")
        }
        print("Other listeners:")
        for o in snap.others {
            print("   \(o.name) ×\(o.pids.count): \(o.ports.map { String($0.port) }.joined(separator: ", "))")
        }
        print("\n\(snap.taskCount) \(snap.taskCount == 1 ? "task" : "tasks"), \(snap.hiddenCount) hidden, scan \(Int(snap.scanDuration * 1000)) ms")
    }
}
