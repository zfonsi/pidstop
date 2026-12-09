import Darwin
import Foundation

/// Takes a snapshot of all processes and turns it into project groups with dev tasks.
/// Not thread-safe: always call from the same serial queue.
final class ProcessScanner: @unchecked Sendable {
    private let git = GitResolver()
    private var lastCPU: [String: UInt64] = [:]
    private var lastScanAt: Date?
    private var argBuffer: [UInt8] = []
    private let myPid = getpid()
    private let myUid = getuid()

    func scan(options: ScanOptions) -> Snapshot {
        if Demo.isActive { return Demo.snapshot() }
        let t0 = Date()
        let procs = collect()
        lastScanAt = t0

        // Tree structure
        var children: [pid_t: [pid_t]] = [:]
        for p in procs.values { children[p.ppid, default: []].append(p.pid) }

        let candidates = Set(procs.values.filter { $0.uid == myUid && Classifier.isCandidate($0, myPid: myPid) }.map(\.pid))
        func isMember(_ pid: pid_t) -> Bool {
            if candidates.contains(pid) { return true }
            guard let p = procs[pid], p.uid == myUid else { return false }
            return Classifier.isWrapperShell(p)
        }
        func climb(_ pid: pid_t) -> pid_t {
            var r = pid
            var hops = 0
            while let par = procs[r]?.ppid, par > 1, par != myPid, isMember(par), hops < 128 {
                r = par
                hops += 1
            }
            return r
        }
        func entryRoots(_ r: pid_t) -> [pid_t] {
            guard let p = procs[r], Classifier.isWrapperShell(p) else { return [r] }
            let kids = (children[r] ?? []).filter(isMember)
            if kids.isEmpty { return [r] }
            return kids.flatMap(entryRoots)
        }
        func descendants(_ root: pid_t) -> [ProcInfo] {
            var out: [ProcInfo] = []
            var stack = [root]
            var seen = Set<pid_t>()
            while let pid = stack.popLast() {
                guard seen.insert(pid).inserted, let p = procs[pid] else { continue }
                out.append(p)
                stack.append(contentsOf: children[pid] ?? [])
            }
            return out
        }

        var roots = Set<pid_t>()
        for c in candidates { roots.formUnion(entryRoots(climb(c))) }

        var tasks: [DevTask] = []
        var hiddenCount = 0
        var claimed = Set<pid_t>()
        for rootPid in roots {
            guard let root = procs[rootPid] else { continue }
            let members = descendants(rootPid)
            claimed.formUnion(members.map(\.pid))
            let task = makeTask(root: root, members: members, procs: procs, children: children, options: options)
            if isHidden(task, options: options) { hiddenCount += 1; continue }
            tasks.append(task)
        }

        var snapshot = Snapshot()
        snapshot.groups = group(tasks)
        snapshot.others = otherListeners(procs: procs, excluding: claimed)
        snapshot.hiddenCount = hiddenCount
        snapshot.scannedAt = Date()
        snapshot.scanDuration = Date().timeIntervalSince(t0)
        return snapshot
    }

    // MARK: Collection

    private func collect() -> [pid_t: ProcInfo] {
        let now = Date()
        let dt = lastScanAt.map { now.timeIntervalSince($0) } ?? 0
        var newCPU: [String: UInt64] = [:]
        var procs: [pid_t: ProcInfo] = [:]

        for pid in LibProc.allPids() where pid > 0 {
            guard let bsd = LibProc.bsdInfo(pid) else { continue }
            if bsd.pbi_status == 5 { continue } // SZOMB
            let start = Date(timeIntervalSince1970: Double(bsd.pbi_start_tvsec) + Double(bsd.pbi_start_tvusec) / 1_000_000)

            guard bsd.pbi_uid == myUid else {
                procs[pid] = ProcInfo(pid: pid, ppid: pid_t(bsd.pbi_ppid), uid: bsd.pbi_uid, startTime: start,
                                      name: LibProc.name(pid), exePath: "", cwd: "", argv: [], ports: [],
                                      residentBytes: 0, cpuNanos: 0)
                continue
            }

            let exe = LibProc.executablePath(pid)
            let system = Classifier.isSystemPath(exe)
            let cwd = system ? "" : (LibProc.currentDirectory(pid) ?? "")
            let argv = system ? [] : (LibProc.arguments(pid, includeEnvironment: false, buffer: &argBuffer)?.argv ?? [])
            let ports = LibProc.listeningPorts(pid)
            let ti = LibProc.taskInfo(pid)
            let cpu = ti.map { UInt64(Double($0.pti_total_user &+ $0.pti_total_system) * LibProc.ticksToNanos) } ?? 0
            var name = exe.isEmpty ? LibProc.name(pid) : Classifier.baseName(exe)
            if name.isEmpty { name = LibProc.name(pid) }

            var p = ProcInfo(pid: pid, ppid: pid_t(bsd.pbi_ppid), uid: bsd.pbi_uid, startTime: start, name: name,
                             exePath: exe, cwd: cwd, argv: argv, ports: ports,
                             residentBytes: ti?.pti_resident_size ?? 0, cpuNanos: cpu)
            newCPU[p.key] = cpu
            if dt > 0.2, let prev = lastCPU[p.key], cpu >= prev {
                p.cpuPercent = Double(cpu - prev) / (dt * 1_000_000_000) * 100
            }
            procs[pid] = p
        }
        lastCPU = newCPU
        return procs
    }

    // MARK: Tasks

    private func makeTask(root: ProcInfo, members: [ProcInfo], procs: [pid_t: ProcInfo],
                          children: [pid_t: [pid_t]], options: ScanOptions) -> DevTask {
        var cwd = root.cwd
        if !Classifier.isProjectLike(cwd), let better = members.first(where: { Classifier.isProjectLike($0.cwd) }) {
            cwd = better.cwd
        }
        let cwdMissing = !cwd.isEmpty && cwd != "/" && !FileManager.default.fileExists(atPath: cwd)

        // Ports, deduplicated by number (IPv4 + IPv6 sockets of the same server)
        var byPort: [UInt16: PortRef] = [:]
        for m in members {
            for lp in m.ports {
                let ref = PortRef(port: lp.port, scope: lp.scope, pid: m.pid,
                                  ownerLabel: Classifier.label(for: m), kind: Classifier.portKind(port: lp.port, owner: m))
                if let existing = byPort[lp.port] {
                    if existing.scope != .any && lp.scope == .any { byPort[lp.port] = ref }
                } else {
                    byPort[lp.port] = ref
                }
            }
        }
        let ports = byPort.values.sorted { $0.port < $1.port }

        // Interesting children for the expanded view
        let memberSet = Set(members.map(\.pid))
        let interesting = members.dropFirst().filter { m in
            if Classifier.isShell(m) { return false }
            if !m.ports.isEmpty { return true }
            let kids = (children[m.pid] ?? []).filter { memberSet.contains($0) }
            return kids.isEmpty && Classifier.isCandidate(m, myPid: myPid)
        }
        .sorted { a, b in
            let pa = a.ports.map(\.port).min() ?? .max
            let pb = b.ports.map(\.port).min() ?? .max
            return pa != pb ? pa < pb : a.pid < b.pid
        }

        var launcher = detectLauncher(root: root, procs: procs)
        var logPath: String?
        if let managed = options.managedLaunches[root.pid], abs(managed.startedAt.timeIntervalSince(root.startTime)) < 15 {
            launcher = .pidstop
            logPath = managed.logPath
        }
        if logPath == nil {
            // e.g. Claude Code background tasks, `nohup`, `cmd > dev.log 2>&1 &` → output lands in a file we can read
            for m in members.prefix(8) {
                if case .file(let path) = LibProc.output(m.pid) { logPath = path; break }
            }
        }

        return DevTask(
            root: root,
            members: members,
            ports: ports,
            label: Classifier.label(for: root),
            tags: Classifier.tags(for: members),
            launcher: launcher,
            cwd: cwd,
            cwdMissing: cwdMissing,
            children: Array(interesting.prefix(40)),
            cpuPercent: members.reduce(0) { $0 + $1.cpuPercent },
            residentBytes: members.reduce(0) { $0 + $1.residentBytes },
            logPath: logPath
        )
    }

    private func detectLauncher(root: ProcInfo, procs: [pid_t: ProcInfo]) -> Launcher {
        var cur = root.ppid
        var viaShell = false
        var interactive = false
        var hops = 0
        while cur > 1, let p = procs[cur], hops < 64 {
            hops += 1
            if p.pid == myPid { return .pidstop }
            if p.name == "git" { return .gitHook }
            if let agent = Classifier.agentNames[p.name] {
                return viaShell ? .agent(agent) : .agentTool(agent)
            }
            if ["tmux", "screen", "zellij"].contains(p.name) { return .terminal(p.name) }
            if let app = Classifier.appBundle(of: p.exePath) {
                switch AppCatalog.role(ofAppAt: app.path) {
                case (.terminal, let name)?: return .terminal(name)
                case (.editor, let name)?: return interactive ? .editorTerminal(name) : .editor(name)
                case nil: break
                }
                if let t = Classifier.terminalApps[app.name] { return .terminal(t) }
                if let e = Classifier.editorApps[app.name] { return interactive ? .editorTerminal(e) : .editor(e) }
                return .app(app.name)
            }
            if Classifier.isShell(p) {
                viaShell = true
                if !Classifier.isWrapperShell(p) { interactive = true }
            }
            cur = p.ppid
        }
        return .orphan
    }

    private func isHidden(_ task: DevTask, options: ScanOptions) -> Bool {
        if options.hiddenCommands.contains(task.root.commandLine) { return true }
        // Short-lived commands (gh, grep, a build step …) — only show once they stick around.
        if task.ports.isEmpty, task.launcher != .pidstop, Date().timeIntervalSince(task.root.startTime) < 8 { return true }
        switch task.launcher {
        case .gitHook:
            return true
        case .agentTool, .editor:
            return task.ports.isEmpty && !options.showAgentTools
        default:
            return false
        }
    }

    // MARK: Grouping

    private func group(_ tasks: [DevTask]) -> [ProjectGroup] {
        var groups: [String: ProjectGroup] = [:]
        for task in tasks {
            let key: String
            let make: () -> ProjectGroup
            if !task.cwd.isEmpty, let loc = git.location(for: task.cwd) {
                key = loc.root
                make = {
                    ProjectGroup(path: loc.root,
                                 title: Classifier.baseName(loc.mainRoot),
                                 branch: self.git.branch(of: loc),
                                 isWorktree: loc.isWorktree,
                                 worktreeName: loc.isWorktree ? Classifier.baseName(loc.root) : nil,
                                 tasks: [])
                }
            } else if Classifier.isProjectLike(task.cwd) {
                let root = task.cwdMissing ? task.cwd : git.projectRoot(for: task.cwd)
                key = root
                make = { ProjectGroup(path: root, title: Classifier.baseName(root), branch: nil, isWorktree: false, worktreeName: nil, tasks: []) }
            } else {
                key = ""
                make = { ProjectGroup(path: "", title: "No project", branch: nil, isWorktree: false, worktreeName: nil, tasks: []) }
            }
            if groups[key] == nil { groups[key] = make() }
            groups[key]!.tasks.append(task)
        }

        for key in groups.keys {
            groups[key]!.tasks.sort { a, b in
                let pa = a.ports.first?.port ?? .max
                let pb = b.ports.first?.port ?? .max
                return pa != pb ? pa < pb : a.label.localizedStandardCompare(b.label) == .orderedAscending
            }
        }

        return Array(groups.values).sorted(by: .nameAscending)
    }

    private func otherListeners(procs: [pid_t: ProcInfo], excluding claimed: Set<pid_t>) -> [OtherListener] {
        var buckets: [String: (bundle: String?, pids: [pid_t], ports: [PortRef])] = [:]
        for p in procs.values where p.uid == myUid && !p.ports.isEmpty && !claimed.contains(p.pid) && p.pid != myPid {
            let app = Classifier.appBundle(of: p.exePath)
            let name = app?.name ?? p.name
            var bucket = buckets[name] ?? (app?.path, [], [])
            bucket.pids.append(p.pid)
            for lp in p.ports where !bucket.ports.contains(where: { $0.port == lp.port }) {
                bucket.ports.append(PortRef(port: lp.port, scope: lp.scope, pid: p.pid, ownerLabel: p.name,
                                            kind: Classifier.portKind(port: lp.port, owner: p)))
            }
            buckets[name] = bucket
        }
        return buckets.map { OtherListener(name: $0.key, bundlePath: $0.value.bundle, pids: $0.value.pids.sorted(),
                                           ports: $0.value.ports.sorted { $0.port < $1.port }) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
