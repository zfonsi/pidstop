import Foundation

/// Made-up projects for screenshots and demos (`--demo`), so no real paths, project names or branches
/// end up in the README. Kill and restart are disabled while it is active: the fake PIDs could belong
/// to real processes.
enum Demo {
    static let isActive = CommandLine.arguments.contains("--demo")

    static func snapshot() -> Snapshot {
        let now = Date()
        var nextPid: pid_t = 40_100
        let code = Classifier.home + "/Developer"

        func proc(_ argv: [String], cwd: String, ports: [UInt16] = [], scope: ListenPort.Scope = .loopback,
                  age: TimeInterval, mb: UInt64, cpu: Double = 0) -> ProcInfo {
            nextPid += 37
            let exe = argv[0].hasPrefix("/") ? argv[0] : "/opt/homebrew/bin/" + argv[0]
            var p = ProcInfo(pid: nextPid, ppid: 1, uid: getuid(), startTime: now.addingTimeInterval(-age),
                             name: (argv[0] as NSString).lastPathComponent, exePath: exe, cwd: cwd, argv: argv,
                             ports: ports.map { ListenPort(port: $0, scope: scope) },
                             residentBytes: mb * 1_048_576, cpuNanos: 0)
            p.cpuPercent = cpu
            return p
        }

        func port(_ number: UInt16, _ p: ProcInfo, _ kind: PortKind = .http) -> PortRef {
            PortRef(port: number, scope: p.ports.first?.scope ?? .loopback, pid: p.pid, ownerLabel: p.name, kind: kind)
        }

        func task(_ root: ProcInfo, label: String, tags: [String], launcher: Launcher,
                  children: [ProcInfo] = [], ports: [PortRef], logPath: String? = nil) -> DevTask {
            let members = [root] + children
            var t = DevTask(root: root, members: members, ports: ports, label: label, tags: tags, launcher: launcher,
                            cwd: root.cwd, cwdMissing: false, children: children,
                            cpuPercent: members.reduce(0) { $0 + $1.cpuPercent },
                            residentBytes: members.reduce(0) { $0 + $1.residentBytes })
            t.logPath = logPath
            return t
        }

        // tablebook (main): Next.js + Redis + Postgres behind one `pnpm dev`
        let shop = code + "/tablebook"
        let shopRoot = proc(["pnpm", "dev"], cwd: shop, age: 3 * 3600 + 12 * 60, mb: 48)
        let shopNext = proc(["node", "next", "dev"], cwd: shop, ports: [3000], age: 3 * 3600 + 11 * 60, mb: 412, cpu: 3.1)
        let shopRedis = proc(["redis-server", "*:6379"], cwd: shop, ports: [6379], age: 3 * 3600 + 11 * 60, mb: 9)
        let shopPg = proc(["postgres", "-D", "./.data/pg"], cwd: shop, ports: [5432], age: 3 * 3600 + 11 * 60, mb: 64)
        let shopTask = task(shopRoot, label: "pnpm dev", tags: ["Next.js"], launcher: .editorTerminal("VS Code"),
                            children: [shopNext, shopRedis, shopPg],
                            ports: [port(3000, shopNext), port(5432, shopPg, .service("postgres")),
                                    port(6379, shopRedis, .service("redis"))])

        // tablebook worktree, started by an agent
        let wt = shop + "/.worktrees/waitlist-sms"
        let wtRoot = proc(["pnpm", "dev", "--port", "3001"], cwd: wt, age: 25 * 60, mb: 44)
        let wtNext = proc(["node", "next", "dev", "--port", "3001"], cwd: wt, ports: [3001], age: 25 * 60, mb: 388, cpu: 11.4)
        let wtTask = task(wtRoot, label: "pnpm dev --port 3001", tags: ["Next.js"], launcher: .agent("Claude Code"),
                          children: [wtNext], ports: [port(3001, wtNext)],
                          logPath: NSTemporaryDirectory() + "pidstop-demo.log")
        let wtStorybook = proc(["node", "storybook", "dev", "-p", "6006"], cwd: wt, ports: [6006], age: 22 * 60, mb: 290)
        let storyTask = task(wtStorybook, label: "storybook dev -p 6006", tags: ["Storybook"], launcher: .agent("Claude Code"),
                             ports: [port(6006, wtStorybook)])

        // marketing website: Astro in iTerm
        let blog = code + "/website"
        let astro = proc(["node", "astro", "dev"], cwd: blog, ports: [4321], age: 2 * 86_400 + 4 * 3600, mb: 156)
        let blogTask = task(astro, label: "astro dev", tags: ["Astro"], launcher: .terminal("iTerm"), ports: [port(4321, astro)])

        // billing-service: Go server whose terminal is long gone
        let api = code + "/billing-service"
        let air = proc(["air", "-c", ".air.toml"], cwd: api, age: 6 * 86_400 + 2 * 3600, mb: 21)
        let server = proc([api + "/tmp/main"], cwd: api, ports: [8080, 2345], scope: .any, age: 6 * 86_400 + 2 * 3600, mb: 37, cpu: 0.4)
        let apiTask = task(air, label: "air -c .air.toml", tags: ["Go"], launcher: .orphan, children: [server],
                           ports: [port(8080, server), port(2345, server, .debug)])

        // tablebook-mobile: Expo from the editor terminal
        let mobile = code + "/tablebook-mobile"
        let expo = proc(["node", "expo", "start"], cwd: mobile, ports: [8081], scope: .any, age: 47 * 60, mb: 233, cpu: 1.2)
        let expoTask = task(expo, label: "expo start", tags: ["Expo"], launcher: .editorTerminal("Cursor"), ports: [port(8081, expo)])

        // no project folder
        let ngrok = proc(["ngrok", "http", "3000"], cwd: Classifier.home, ports: [4040], age: 52 * 60, mb: 28)
        let ngrokTask = task(ngrok, label: "ngrok http 3000", tags: ["Tunnel"], launcher: .terminal("Ghostty"), ports: [port(4040, ngrok)])

        var snap = Snapshot()
        snap.groups = [
            ProjectGroup(path: shop, title: "tablebook", branch: "main", isWorktree: false, worktreeName: nil, tasks: [shopTask]),
            ProjectGroup(path: wt, title: "tablebook", branch: "feat/waitlist-sms", isWorktree: true,
                         worktreeName: "waitlist-sms", tasks: [wtTask, storyTask]),
            ProjectGroup(path: blog, title: "website", branch: "main", isWorktree: false, worktreeName: nil, tasks: [blogTask]),
            ProjectGroup(path: api, title: "billing-service", branch: "fix/invoice-rounding", isWorktree: false, worktreeName: nil, tasks: [apiTask]),
            ProjectGroup(path: mobile, title: "tablebook-mobile", branch: "release/2.4", isWorktree: false, worktreeName: nil, tasks: [expoTask]),
            ProjectGroup(path: "", title: "No project", branch: nil, isWorktree: false, worktreeName: nil, tasks: [ngrokTask]),
        ]
        let docker = proc(["/Applications/Docker.app/Contents/MacOS/com.docker.backend"], cwd: "/", ports: [5433], age: 9 * 86_400, mb: 310)
        snap.others = [OtherListener(name: "Docker", bundlePath: "/Applications/Docker.app", pids: [docker.pid],
                                     ports: [port(5433, docker, .service("postgres"))])]
        snap.scannedAt = now
        snap.scanDuration = 0.012
        return snap
    }
}
