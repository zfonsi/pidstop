import Foundation

/// Heuristics that decide what counts as a "dev process" and how to name it.
enum Classifier {
    static let home = NSHomeDirectory()

    static let shellNames: Set<String> = ["zsh", "bash", "sh", "fish", "dash", "tcsh", "csh", "ksh", "nu", "-zsh", "-bash", "-sh", "login"]

    /// Never shown as dev processes themselves (but their children may be).
    static let neverDev: Set<String> = [
        "claude", "codex", "gemini", "opencode", "cursor-agent", "aider", "amp",
        "tmux", "screen", "zellij", "vim", "nvim", "vi", "hx", "emacs", "nano", "less", "more", "man",
        "top", "htop", "btop", "sudo", "caffeinate", "git", "ssh-agent", "gpg-agent", "mosh-client",
        "watch", "Pidstop", "script",
    ]

    /// Only interesting when they actually hold a listening port (e.g. ssh tunnels).
    static let portOnly: Set<String> = ["ssh", "tail", "sleep", "cat", "open", "say", "afplay"]

    static let agentNames: [String: String] = [
        "claude": "Claude Code", "codex": "Codex", "gemini": "Gemini CLI",
        "opencode": "opencode", "cursor-agent": "Cursor Agent", "aider": "aider", "amp": "Amp",
    ]

    /// Fallback by app name for launchers that aren't in `AppCatalog` (which matches by bundle id).
    static let terminalApps: [String: String] = [
        "Terminal": "Terminal", "iTerm": "iTerm", "iTerm2": "iTerm", "Ghostty": "Ghostty",
        "Warp": "Warp", "WezTerm": "WezTerm", "Alacritty": "Alacritty", "kitty": "kitty",
        "Hyper": "Hyper", "Tabby": "Tabby", "Rio": "Rio", "Wave": "Wave",
    ]

    static let editorApps: [String: String] = [
        "Visual Studio Code": "VS Code", "Visual Studio Code - Insiders": "VS Code Insiders",
        "Cursor": "Cursor", "Zed": "Zed", "Windsurf": "Windsurf", "Sublime Text": "Sublime Text",
        "WebStorm": "WebStorm", "IntelliJ IDEA": "IntelliJ", "Nova": "Nova", "Xcode": "Xcode",
        "Android Studio": "Android Studio", "VSCodium": "VSCodium", "Trae": "Trae", "Kiro": "Kiro",
        "Void": "Void", "Positron": "Positron", "Antigravity": "Antigravity", "BBEdit": "BBEdit",
        "TextMate": "TextMate", "MacVim": "MacVim", "Emacs": "Emacs",
    ]

    // MARK: Basic predicates

    static func baseName(_ path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return path }
        return String(path[path.index(after: slash)...])
    }

    static func isShell(_ p: ProcInfo) -> Bool {
        if shellNames.contains(p.name) { return true }
        if let a0 = p.argv.first { return shellNames.contains(baseName(a0)) }
        return false
    }

    /// `sh -c "…"`, `zsh -lc …` — a non-interactive wrapper around a real command.
    static func isWrapperShell(_ p: ProcInfo) -> Bool {
        guard isShell(p) else { return false }
        return p.argv.dropFirst().contains { $0.hasPrefix("-") && !$0.hasPrefix("--") && $0.contains("c") }
    }

    static func isSystemPath(_ path: String) -> Bool {
        path.hasPrefix("/System/") || path.hasPrefix("/usr/libexec/") || path.hasPrefix("/usr/sbin/")
            || path.hasPrefix("/sbin/") || path.hasPrefix("/Library/Apple/")
    }

    /// GUI apps and their helpers. Electron inside node_modules and Python.framework stubs are dev runtimes.
    static func isAppBundle(_ path: String) -> Bool {
        guard path.contains(".app/") else { return false }
        if path.contains("/node_modules/") || path.contains("/Python.framework/") || path.contains("/Python3.framework/") {
            return false
        }
        return true
    }

    /// Top-level `.app` bundle of an executable path, e.g. ("Visual Studio Code", "/Applications/Visual Studio Code.app").
    static func appBundle(of path: String) -> (name: String, path: String)? {
        guard isAppBundle(path), let range = path.range(of: ".app/") else { return nil }
        let bundlePath = String(path[..<range.lowerBound]) + ".app"
        let name = baseName(String(path[..<range.lowerBound]))
        return (name, bundlePath)
    }

    static func isProjectLike(_ cwd: String) -> Bool {
        guard !cwd.isEmpty, cwd != "/", cwd != home, cwd != home + "/" else { return false }
        if cwd.hasPrefix(home + "/Library/") { return false }
        for prefix in ["/System", "/Library", "/usr", "/Applications", "/private/var", "/var/", "/opt", "/dev"] where cwd.hasPrefix(prefix) {
            return false
        }
        return true
    }

    static func isCandidate(_ p: ProcInfo, myPid: pid_t) -> Bool {
        if p.pid <= 1 || p.pid == myPid { return false }
        if p.exePath.isEmpty && p.argv.isEmpty { return false }
        if isShell(p) || neverDev.contains(p.name) { return false }
        if isSystemPath(p.exePath) { return false }
        let hasPorts = !p.ports.isEmpty
        let projecty = isProjectLike(p.cwd)
        if isAppBundle(p.exePath) { return hasPorts && projecty }
        if portOnly.contains(p.name) { return hasPorts }
        if !hasPorts && looksLikeLanguageServer(p) { return false }
        return hasPorts || projecty
    }

    static func looksLikeLanguageServer(_ p: ProcInfo) -> Bool {
        p.argv.contains { a in
            a == "--stdio" || a.hasPrefix("--node-ipc") || a.hasPrefix("--clientProcessId")
                || a.contains("language-server") || a.contains("languageserver")
        }
    }

    // MARK: Labels

    private static let runtimes: Set<String> = ["node", "bun", "deno", "python", "python3", "Python", "ruby", "php", "java", "perl"]
    private static let packageRunners = ["pnpm", "npm", "npx", "yarn", "pnpx", "bunx", "corepack"]

    /// Human friendly short command, e.g. "pnpm dev", "vite --host", "server.js 8080".
    static func label(for p: ProcInfo) -> String {
        guard !p.argv.isEmpty else { return p.name.isEmpty ? "PID \(p.pid)" : p.name }
        var exe = baseName(p.argv[0])
        if exe.isEmpty || exe.hasPrefix("-") { exe = p.name }
        var rest = Array(p.argv.dropFirst())

        if isShell(p), let idx = rest.firstIndex(where: { $0.hasPrefix("-") && $0.contains("c") }), idx + 1 < rest.count {
            return shorten(rest[idx + 1])
        }

        if exe.hasPrefix("pnpm") { return shorten((["pnpm"] + rest).joined(separator: " ")) }

        if runtimes.contains(exe) || runtimes.contains(p.name) {
            let runtime = exe == "Python" || exe.hasPrefix("python") ? "python" : exe
            // Drop runtime flags (but keep --run and -m which carry meaning)
            var flags: [String] = []
            while let first = rest.first, first.hasPrefix("-") {
                if first == "--run" || first == "-m" {
                    return shorten(([runtime] + rest).joined(separator: " "))
                }
                flags.append(first)
                rest.removeFirst()
            }
            guard let script = rest.first else { return shorten(([runtime] + flags).joined(separator: " ")) }
            let args = rest.dropFirst().map(prettyArg)
            let scriptName = scriptDisplayName(script)
            return shorten(([scriptName] + args).joined(separator: " "))
        }

        return shorten(([exe] + rest.map(prettyArg)).joined(separator: " "))
    }

    /// "…/node_modules/.pnpm/vite@8/node_modules/vite/bin/vite.js" → "vite", "/usr/local/bin/pnpm" → "pnpm".
    static func scriptDisplayName(_ script: String) -> String {
        let base = baseName(script)
        for runner in packageRunners {
            if base == runner || base == "\(runner).js" || base == "\(runner).cjs" || base == "\(runner)-cli.js" {
                return runner
            }
        }
        let rooted = script.hasPrefix("/") ? script : "/" + script
        if let range = rooted.range(of: "/node_modules/", options: .backwards) {
            let after = rooted[range.upperBound...].split(separator: "/")
            if let first = after.first {
                if first.hasPrefix("@"), after.count > 1 { return "\(first)/\(after[1])" }
                if first != ".bin" { return String(first) }
                if after.count > 1 { return String(after[1]) }
            }
        }
        return base
    }

    private static func prettyArg(_ arg: String) -> String {
        if arg.hasPrefix("/") && arg.count > 40 { return "…/" + baseName(arg) }
        return arg
    }

    private static func shorten(_ s: String, max: Int = 72) -> String {
        // Some daemons (redis …) pad their process title with spaces.
        let oneLine = s.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).joined(separator: " ")
        return oneLine.count > max ? String(oneLine.prefix(max - 1)) + "…" : oneLine
    }

    // MARK: Tags / frameworks

    private static let tagRules: [(needle: String, tag: String)] = [
        ("vite", "Vite"), ("next", "Next.js"), ("nuxt", "Nuxt"), ("nuxi", "Nuxt"), ("astro", "Astro"),
        ("ionic", "Ionic"), ("@capacitor", "Capacitor"), ("expo", "Expo"), ("metro", "Metro"),
        ("react-native", "React Native"), ("webpack", "Webpack"), ("storybook", "Storybook"),
        ("electron", "Electron"), ("@angular/cli", "Angular"), ("nodemon", "nodemon"),
        ("vitest", "Vitest"), ("jest", "Jest"), ("playwright", "Playwright"), ("headless", "Headless Browser"),
        ("http.server", "http.server"), ("runserver", "Django"), ("uvicorn", "Uvicorn"), ("flask", "Flask"),
        ("rails", "Rails"), ("mongod", "MongoDB"), ("redis-server", "Redis"), ("minio", "MinIO"),
        ("postgres", "Postgres"), ("mysqld", "MySQL"), ("docker", "Docker"), ("--inspect", "Debugger"),
        ("concurrently", "concurrently"), ("tsx", "tsx"), ("esbuild", "esbuild"), ("turbo", "Turbo"),
    ]

    static func tags(for members: [ProcInfo]) -> [String] {
        var seen = Set<String>()
        var tags: [String] = []
        let haystacks = members.map { ($0.name + " " + $0.argv.prefix(6).joined(separator: " ")).lowercased() }
        for rule in tagRules {
            if haystacks.contains(where: { matches($0, rule.needle) }), !seen.contains(rule.tag) {
                seen.insert(rule.tag)
                tags.append(rule.tag)
            }
        }
        for p in members where p.name == "adb" || p.name == "sdb" {
            let t = p.name == "adb" ? "ADB" : "Tizen SDB"
            if seen.insert(t).inserted { tags.append(t) }
        }
        if members.contains(where: { $0.name == "ssh" && !$0.ports.isEmpty }), seen.insert("SSH tunnel").inserted {
            tags.append("SSH tunnel")
        }
        // esbuild / concurrently / tsx are noise when a "real" framework was found
        if tags.count > 1 { tags.removeAll { ["esbuild", "concurrently", "tsx"].contains($0) } }
        return Array(tags.prefix(5))
    }

    private static func matches(_ haystack: String, _ needle: String) -> Bool {
        guard let r = haystack.range(of: needle) else { return false }
        // Avoid matching "next" inside random words like "nextcloud-sync" too eagerly: require a boundary before.
        if r.lowerBound == haystack.startIndex { return true }
        let before = haystack[haystack.index(before: r.lowerBound)]
        return !before.isLetter
    }

    // MARK: Ports

    static func portKind(port: UInt16, owner p: ProcInfo) -> PortKind {
        let n = p.name.lowercased()
        if n.contains("mongod") { return .service("mongo") }
        if n.contains("redis") { return .service("redis") }
        if n.contains("postgres") { return .service("postgres") }
        if n.contains("mysqld") || n.contains("mariadb") { return .service("mysql") }
        if n == "ssh" { return .service("ssh") }
        if n == "adb" { return .service("adb") }
        if n == "sdb" { return .service("sdb") }
        if (9229...9239).contains(port), p.argv.contains(where: { $0.hasPrefix("--inspect") }) { return .debug }
        return .http
    }
}
