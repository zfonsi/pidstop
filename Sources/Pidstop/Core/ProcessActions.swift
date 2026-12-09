import AppKit
import Darwin
import Foundation

enum ActionError: LocalizedError {
    case noArguments
    case missingDirectory(String)
    case spawnFailed(String)
    case stillRunning([pid_t])
    case appNotFound(String)

    var errorDescription: String? {
        switch self {
        case .noArguments: return "Couldn’t read the process’s command line."
        case .missingDirectory(let p): return "Folder no longer exists: \(Format.abbreviate(p))"
        case .spawnFailed(let m): return "Launch failed: \(m)"
        case .stillRunning(let pids):
            let list = pids.map(String.init).joined(separator: ", ")
            return pids.count == 1 ? "Process still running (PID \(list))." : "Processes still running (PIDs \(list))."
        case .appNotFound(let n): return "\(n) is not installed."
        }
    }
}

/// Everything you can do with a process: kill, restart, open in editor/terminal/browser.
/// Shared by the menu bar app and the terminal UI.
enum ProcessActions {
    // MARK: Kill

    static func isRunning(_ pid: pid_t) -> Bool {
        guard let bsd = LibProc.bsdInfo(pid) else { return false }
        return bsd.pbi_status != 5 // SZOMB
    }

    /// Current descendants of `root` (fresh, not from a stale snapshot).
    static func liveTree(_ root: pid_t) -> [pid_t] {
        var children: [pid_t: [pid_t]] = [:]
        for pid in LibProc.allPids() {
            if let bsd = LibProc.bsdInfo(pid) { children[pid_t(bsd.pbi_ppid), default: []].append(pid) }
        }
        var out: [pid_t] = []
        var stack = [root]
        var seen = Set<pid_t>()
        while let pid = stack.popLast() {
            guard seen.insert(pid).inserted else { continue }
            out.append(pid)
            stack.append(contentsOf: children[pid] ?? [])
        }
        return out
    }

    /// SIGTERM the whole tree, escalate to SIGKILL after `grace` seconds. Blocks; call off the main thread.
    @discardableResult
    static func terminate(root: pid_t, knownMembers: [pid_t] = [], grace: TimeInterval = 3) -> [pid_t] {
        guard !Demo.isActive else { return [] }   // demo PIDs may belong to real processes
        var pids = liveTree(root)
        for m in knownMembers where !pids.contains(m) && isRunning(m) { pids.append(m) }
        guard !pids.isEmpty else { return [] }

        for pid in pids.reversed() { kill(pid, SIGTERM) }
        if waitUntilGone(pids, timeout: grace) { return [] }

        let left = pids.filter(isRunning)
        for pid in left { kill(pid, SIGKILL) }
        _ = waitUntilGone(left, timeout: 1.5)
        return left.filter(isRunning)
    }

    static func terminate(pids: [pid_t], grace: TimeInterval = 3) -> [pid_t] {
        guard !Demo.isActive else { return [] }
        for pid in pids { kill(pid, SIGTERM) }
        if waitUntilGone(pids, timeout: grace) { return [] }
        let left = pids.filter(isRunning)
        for pid in left { kill(pid, SIGKILL) }
        _ = waitUntilGone(left, timeout: 1.5)
        return left.filter(isRunning)
    }

    private static func waitUntilGone(_ pids: [pid_t], timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            reapChildren()
            if !pids.contains(where: isRunning) { return true }
            usleep(80_000)
        }
        return !pids.contains(where: isRunning)
    }

    /// Collect exit status of processes we spawned, so they don't linger as zombies.
    static func reapChildren() {
        var status: Int32 = 0
        while waitpid(-1, &status, WNOHANG) > 0 {}
    }

    // MARK: Restart

    struct LaunchSpec {
        let exe: String
        let argv: [String]
        let env: [String: String]
        let cwd: String
        let label: String
    }

    static func launchSpec(for task: DevTask) throws -> LaunchSpec {
        if Demo.isActive { throw ActionError.spawnFailed("disabled in demo mode") }
        var buffer: [UInt8] = []
        guard let args = LibProc.arguments(task.root.pid, includeEnvironment: true, buffer: &buffer), !args.argv.isEmpty else {
            throw ActionError.noArguments
        }
        let cwd = task.root.cwd.isEmpty ? task.cwd : task.root.cwd
        guard FileManager.default.fileExists(atPath: cwd) else { throw ActionError.missingDirectory(cwd) }

        var env = args.env
        if env["PATH"] == nil { env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin" }
        if env["HOME"] == nil { env["HOME"] = Classifier.home }

        var exe = task.root.exePath
        if exe.isEmpty || !FileManager.default.isExecutableFile(atPath: exe) {
            exe = resolve(args.argv[0], path: env["PATH"] ?? "") ?? args.argv[0]
        }
        return LaunchSpec(exe: exe, argv: args.argv, env: env, cwd: cwd, label: task.label)
    }

    private static func resolve(_ cmd: String, path: String) -> String? {
        if cmd.hasPrefix("/") { return cmd }
        for dir in path.split(separator: ":") {
            let candidate = "\(dir)/\(cmd)"
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    /// Kill the tree and start the root command again in the background, output → log file.
    static func restartInBackground(_ task: DevTask) throws -> pid_t {
        let spec = try launchSpec(for: task)
        let left = terminate(root: task.pid, knownMembers: task.memberPids)
        if !left.isEmpty { throw ActionError.stillRunning(left) }
        usleep(250_000) // let the OS release the ports
        return try launch(spec)
    }

    @discardableResult
    static func launch(_ spec: LaunchSpec) throws -> pid_t {
        let logURL = Paths.logs.appendingPathComponent("\(Paths.slug(spec.label))-\(Paths.timestamp()).log")
        let header = "[Pidstop] \(Date()) · \(spec.cwd)\n[Pidstop] \(spec.argv.joined(separator: " "))\n\n"
        try? header.write(to: logURL, atomically: true, encoding: .utf8)

        let pid = try spawnDetached(spec, logPath: logURL.path)
        ManagedLaunches.record(pid: pid, logPath: logURL.path)
        return pid
    }

    private static func spawnDetached(_ spec: LaunchSpec, logPath: String) throws -> pid_t {
        var attr: posix_spawnattr_t? = nil
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        let flags = POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        posix_spawnattr_setflags(&attr, Int16(truncatingIfNeeded: flags))
        var emptySet = sigset_t()
        sigemptyset(&emptySet)
        posix_spawnattr_setsigmask(&attr, &emptySet)
        var fullSet = sigset_t()
        sigfillset(&fullSet)
        posix_spawnattr_setsigdefault(&attr, &fullSet)

        var actions: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, logPath, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        posix_spawn_file_actions_adddup2(&actions, 1, 2)
        posix_spawn_file_actions_addchdir_np(&actions, spec.cwd)

        let argv: [UnsafeMutablePointer<CChar>?] = spec.argv.map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = spec.env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, spec.exe, &actions, &attr, argv, envp)
        guard rc == 0 else { throw ActionError.spawnFailed(String(cString: strerror(rc))) }
        return pid
    }

    /// Kill the tree and run the command again in a new terminal window, so you see its output live.
    static func restartInTerminal(_ task: DevTask, terminalBundleID: String) throws {
        let spec = try launchSpec(for: task)
        let left = terminate(root: task.pid, knownMembers: task.memberPids)
        if !left.isEmpty { throw ActionError.stillRunning(left) }
        usleep(250_000)

        // Keep "node"/"pnpm" readable when the exported PATH resolves it, otherwise use the absolute path.
        var argv = spec.argv
        if !argv[0].hasPrefix("/") && resolve(argv[0], path: spec.env["PATH"] ?? "") == nil {
            argv[0] = spec.exe
        }

        var script = "#!/bin/zsh\n"
        script += "cd \(shellQuote(spec.cwd)) || exit 1\n"
        for (key, value) in spec.env.sorted(by: { $0.key < $1.key }) where exportable(key) {
            script += "export \(key)=\(shellQuote(value))\n"
        }
        script += "clear\nprintf '\\e]0;%s\\a' \(shellQuote(spec.label))\n"
        script += "echo \"\\033[2m[Pidstop] \(Format.abbreviate(spec.cwd).replacingOccurrences(of: "\"", with: "")) \\033[0m\"\n"
        script += argv.map(shellQuote).joined(separator: " ") + "\n"
        script += "echo \"\\n\\033[2m[Pidstop] Process exited ($?) – shell stays open.\\033[0m\"\n"
        script += "exec \"${SHELL:-/bin/zsh}\" -l\n"
        try runInTerminal(script: script, name: spec.label, terminalBundleID: terminalBundleID)
    }

    static func tailLog(_ path: String, terminalBundleID: String) throws {
        let script = "#!/bin/zsh\nclear\ntail -n 300 -F \(shellQuote(path))\n"
        try runInTerminal(script: script, name: "log", terminalBundleID: terminalBundleID)
    }

    private static func runInTerminal(script: String, name: String, terminalBundleID: String) throws {
        Paths.cleanupOldCommandFiles()
        let url = Paths.run.appendingPathComponent("\(Paths.slug(name))-\(Paths.timestamp()).command")
        try script.write(to: url, atomically: true, encoding: .utf8)
        chmod(url.path, 0o755)
        let entry = AppCatalog.entry(for: terminalBundleID)
        switch entry?.launch {
        case .ghostty?:
            try launchNewInstance(terminalBundleID, arguments: ["-e", url.path])
        case .arguments(_, let scriptArgs)?:
            try launchNewInstance(terminalBundleID, arguments: fill(scriptArgs, dir: NSHomeDirectory(), script: url.path))
        case .document? where entry?.bundleID == "com.googlecode.iterm2":
            try open([url], withBundleID: terminalBundleID)
        default:
            // Terminal runs .command files; so do Warp users, because Warp takes no commands from other apps.
            try open([url], withBundleID: "com.apple.Terminal")
        }
    }

    /// `warp://action/new_window?path=/some%20folder` – Warp's documented URI scheme.
    static func warpURL(scheme: String, folder: String) -> URL? {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=")
        guard let encoded = folder.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        return URL(string: "\(scheme)://action/new_window?path=\(encoded)")
    }

    static func fill(_ args: [String], dir: String, script: String) -> [String] {
        args.map { $0.replacingOccurrences(of: "{dir}", with: dir).replacingOccurrences(of: "{script}", with: script) }
    }

    /// Like `open -na App --args …`: terminals that take a folder or command as launch arguments.
    private static func launchNewInstance(_ bundleID: String, arguments: [String]) throws {
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            throw ActionError.appNotFound(AppCatalog.name(for: bundleID))
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.createsNewApplicationInstance = true
        config.arguments = arguments
        NSWorkspace.shared.openApplication(at: appURL, configuration: config, completionHandler: nil)
    }

    private static let blockedEnvPrefixes = [
        "TERM", "ITERM", "LC_TERMINAL", "COLORTERM", "SSH_", "XPC_", "__CF", "Apple_", "VSCODE_", "GIT_ASKPASS",
        "SECURITYSESSIONID", "CLAUDE", "OTEL_", "P9K_", "POWERLEVEL", "STARSHIP_", "npm_", "PNPM_SCRIPT", "INIT_CWD",
        "MallocNanoZone", "LaunchInstanceID", "COMMAND_MODE", "ELECTRON_", "ZDOTDIR",
    ]
    private static let blockedEnvKeys: Set<String> = ["SHLVL", "PWD", "OLDPWD", "_", "SHELL", "HOME", "USER", "LOGNAME", "TMPDIR", "LANG"]

    private static func exportable(_ key: String) -> Bool {
        guard !blockedEnvKeys.contains(key), key.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { return false }
        return !blockedEnvPrefixes.contains { key.hasPrefix($0) }
    }

    static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: Opening things

    static func open(_ urls: [URL], withBundleID bundleID: String) throws {
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            throw ActionError.appNotFound(AppCatalog.name(for: bundleID))
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open(urls, withApplicationAt: appURL, configuration: config, completionHandler: nil)
    }

    static func openInEditor(_ path: String, bundleID: String) throws {
        if case .inTerminal(let executable)? = AppCatalog.entry(for: bundleID)?.launch {
            // Login shell so the editor's plugins and language servers find the usual PATH; a shell stays open afterwards.
            let inner = "\(shellQuote(executable)) .; exec \"${SHELL:-/bin/zsh}\" -l"
            let script = "#!/bin/zsh\ncd \(shellQuote(path)) || exit 1\nexec \"${SHELL:-/bin/zsh}\" -l -c \(shellQuote(inner))\n"
            try runInTerminal(script: script, name: AppCatalog.name(for: bundleID), terminalBundleID: Settings.terminalBundleID)
            return
        }
        try open([URL(fileURLWithPath: path, isDirectory: true)], withBundleID: bundleID)
    }

    static func openInTerminal(_ path: String, bundleID: String) throws {
        switch AppCatalog.entry(for: bundleID)?.launch {
        case .warp(let scheme)?:
            guard AppCatalog.isInstalled(bundleID), let url = warpURL(scheme: scheme, folder: path) else {
                throw ActionError.appNotFound(AppCatalog.name(for: bundleID))
            }
            NSWorkspace.shared.open(url)
        case .arguments(let folderArgs, _)?:
            try launchNewInstance(bundleID, arguments: fill(folderArgs, dir: path, script: ""))
        default:
            try open([URL(fileURLWithPath: path, isDirectory: true)], withBundleID: bundleID)
        }
    }

    static func revealInFinder(_ path: String) {
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
    }

    static func openInBrowser(port: UInt16) {
        if let url = URL(string: "http://localhost:\(port)") { NSWorkspace.shared.open(url) }
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

// MARK: - Paths & managed launches

enum Paths {
    static let support: URL = {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Pidstop")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    static let run: URL = {
        let url = support.appendingPathComponent("run")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    static let logs: URL = {
        let url = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("Logs/Pidstop")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    static func slug(_ s: String) -> String {
        let allowed = s.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }
        let collapsed = String(allowed).split(separator: "-").joined(separator: "-")
        return String(collapsed.prefix(40)).isEmpty ? "task" : String(collapsed.prefix(40))
    }

    static func timestamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: Date())
    }

    static func cleanupOldCommandFiles() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: run, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for f in files {
            let date = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if Date().timeIntervalSince(date) > 86_400 { try? fm.removeItem(at: f) }
        }
    }
}

enum ManagedLaunches {
    private static let key = "managedLaunches"

    static func all() -> [pid_t: ManagedLaunch] {
        guard let data = Settings.defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode([String: ManagedLaunch].self, from: data) else { return [:] }
        var out: [pid_t: ManagedLaunch] = [:]
        for (k, v) in decoded { if let pid = pid_t(k) { out[pid] = v } }
        return out
    }

    static func record(pid: pid_t, logPath: String) {
        var current = all().filter { ProcessActions.isRunning($0.key) }
        current[pid] = ManagedLaunch(logPath: logPath, startedAt: Date())
        let encodable = Dictionary(uniqueKeysWithValues: current.map { (String($0.key), $0.value) })
        if let data = try? JSONEncoder().encode(encodable) { Settings.defaults.set(data, forKey: key) }
    }
}
