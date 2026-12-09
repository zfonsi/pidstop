import Foundation

/// One process as seen in a single scan.
struct ProcInfo: Sendable, Identifiable {
    let pid: pid_t
    let ppid: pid_t
    let uid: uid_t
    let startTime: Date
    let name: String
    let exePath: String
    let cwd: String
    let argv: [String]
    let ports: [ListenPort]
    let residentBytes: UInt64
    let cpuNanos: UInt64
    var cpuPercent: Double = 0

    var id: pid_t { pid }
    var key: String { "\(pid)-\(Int(startTime.timeIntervalSince1970))" }
    var commandLine: String { argv.isEmpty ? exePath : argv.joined(separator: " ") }
    var uniquePorts: [UInt16] { Array(Set(ports.map(\.port))).sorted() }
}

enum PortKind: Hashable, Sendable {
    case http
    case service(String)   // mongo, redis, ssh … → click copies "localhost:PORT"
    case debug             // node --inspect

    var opensInBrowser: Bool { if case .http = self { return true } else { return false } }
}

struct PortRef: Hashable, Sendable, Identifiable {
    let port: UInt16
    let scope: ListenPort.Scope
    let pid: pid_t
    let ownerLabel: String
    let kind: PortKind
    var id: String { "\(pid):\(port)" }
}

/// Who started a process tree.
enum Launcher: Hashable, Sendable {
    case terminal(String)
    case editorTerminal(String)
    case agent(String)        // e.g. Claude Code background task
    case agentTool(String)    // e.g. an MCP server spawned directly by an agent
    case editor(String)       // spawned by an editor's extension host
    case app(String)
    case portier
    case orphan
    case gitHook
}

/// A dev "task": the root of a process tree plus everything below it.
struct DevTask: Sendable, Identifiable {
    let root: ProcInfo
    let members: [ProcInfo]          // root + all descendants
    let ports: [PortRef]
    let label: String
    let tags: [String]
    let launcher: Launcher
    let cwd: String
    let cwdMissing: Bool
    let children: [ProcInfo]         // interesting sub-processes for the expanded view
    let cpuPercent: Double
    let residentBytes: UInt64
    var logPath: String?

    var id: String { root.key }
    var pid: pid_t { root.pid }
    var memberPids: [pid_t] { members.map(\.pid) }
    var processCount: Int { members.filter { !Classifier.isShell($0) }.count }
}

/// Git checkout (main repo or worktree) or plain folder the tasks run in.
struct ProjectGroup: Sendable, Identifiable {
    let path: String          // "" for the "Sonstige" bucket
    let title: String
    let branch: String?
    let isWorktree: Bool
    let worktreeName: String?
    var tasks: [DevTask]

    var id: String { path.isEmpty ? "__other__" : path }
    var isMisc: Bool { path.isEmpty }
}

/// Listening processes that are not dev tasks (apps, helpers …), grouped by app.
struct OtherListener: Sendable, Identifiable {
    let name: String
    let bundlePath: String?
    let pids: [pid_t]
    let ports: [PortRef]
    var id: String { name }
}

struct Snapshot: Sendable {
    var groups: [ProjectGroup] = []
    var others: [OtherListener] = []
    var hiddenCount = 0
    var scannedAt = Date.distantPast
    var scanDuration: TimeInterval = 0

    var tasks: [DevTask] { groups.flatMap(\.tasks) }
    var taskCount: Int { groups.reduce(0) { $0 + $1.tasks.count } }
    var portCount: Int { groups.reduce(0) { $0 + $1.tasks.reduce(0) { $0 + $1.ports.count } } }

    static let empty = Snapshot()

    /// Search across project, branch, path, command, tags and ports.
    func groups(matching query: String) -> [ProjectGroup] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return groups }
        let portQuery = q.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
        return groups.compactMap { g in
            if [g.title, g.branch ?? "", g.path, g.worktreeName ?? ""].contains(where: { $0.lowercased().contains(q) }) { return g }
            var copy = g
            copy.tasks = g.tasks.filter { t in
                t.label.lowercased().contains(q) || t.root.commandLine.lowercased().contains(q)
                    || t.ports.contains { String($0.port).hasPrefix(portQuery) }
                    || t.tags.contains { $0.lowercased().contains(q) }
            }
            return copy.tasks.isEmpty ? nil : copy
        }
    }

    func others(matching query: String) -> [OtherListener] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return others }
        let portQuery = q.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
        return others.filter { o in o.name.lowercased().contains(q) || o.ports.contains { String($0.port).hasPrefix(portQuery) } }
    }

    /// Finds the task that owns a port, or contains a PID.
    func task(for target: String) -> (task: DevTask, member: ProcInfo?)? {
        let cleaned = target.trimmingCharacters(in: CharacterSet(charactersIn: ": "))
        guard let n = Int(cleaned) else { return nil }
        if n <= 65535, let t = tasks.first(where: { $0.ports.contains { $0.port == UInt16(n) } }) {
            let owner = t.ports.first { $0.port == UInt16(n) }.flatMap { p in t.members.first { $0.pid == p.pid } }
            return (t, owner)
        }
        if let t = tasks.first(where: { $0.members.contains { $0.pid == pid_t(n) } }) {
            return (t, t.members.first { $0.pid == pid_t(n) })
        }
        return nil
    }
}

struct ScanOptions: Sendable {
    var showAgentTools = false
    var hiddenCommands: Set<String> = []
    var managedLaunches: [pid_t: ManagedLaunch] = [:]
}

/// A process Portier (re)started itself — we know its log file.
struct ManagedLaunch: Codable, Sendable, Hashable {
    let logPath: String
    let startedAt: Date
}
