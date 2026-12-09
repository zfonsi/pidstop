import AppKit
import Darwin
import Foundation

/// Full-screen, live-updating terminal UI (`pid`).
final class TUI {
    // MARK: Types

    private enum RowKind {
        case group(ProjectGroup)
        case task(DevTask, ProjectGroup)
        case child(ProcInfo, DevTask, ProjectGroup, last: Bool)
        case othersHeader(Int)
        case other(OtherListener)
        case blank
    }

    private struct Row {
        let id: String
        let kind: RowKind
        var selectable: Bool { if case .blank = kind { return false } else { return true } }
    }

    private enum Pending {
        case kill(DevTask)
        case killChild(ProcInfo, DevTask)
        case killGroup(ProjectGroup)
        case killAll
        case killOther(OtherListener)
    }

    private enum Message {
        case snapshot(Snapshot)
        case done(id: String, ok: String?, error: String?)
        case stats(SystemSample)
        case resize
        case quit
    }

    // MARK: State

    private let term = Terminal()
    private let scanner = ProcessScanner()
    private let scanQueue = DispatchQueue(label: "pidstop.tui.scan", qos: .userInitiated)
    private let workQueue = DispatchQueue(label: "pidstop.tui.work", qos: .userInitiated, attributes: .concurrent)
    private let lock = NSLock()
    private var inbox: [Message] = []
    private var wake: [Int32] = [-1, -1]
    private var signalSources: [DispatchSourceSignal] = []

    private var snapshot = Snapshot.empty
    private var hasData = false
    private var rows: [Row] = []
    private var selectedID: String?
    private var selectedHint = 0
    private var scrollTop = 0
    private var collapsed = Set<String>()
    private var expanded = Set<String>()
    private var othersExpanded = false
    private var sort = Settings.groupSort
    private var search = ""
    private var searching = false
    private var pending: Pending? { didSet { confirmChoice = 0 } }
    /// 0 = "Kill", 1 = "Cancel" in the confirm dialog.
    private var confirmChoice = 0
    private var confirmButtons: [Rect] = []
    private var status: (text: String, error: Bool, at: Date)?
    private var busy: [String: String] = [:]
    private var showHelp = false
    private var showStats = false
    private var logPanel: LogPanel?
    private var settingsPanel: SettingsPanel?
    private var lastLogCheck = Date.distantPast
    private let sampler = SystemSampler()
    private let statsQueue = DispatchQueue(label: "pidstop.tui.stats", qos: .utility)
    private var statsTimer: DispatchSourceTimer?
    private var history = SystemHistory(capacity: 300)
    private var statsChip: Range<Int>?
    private var statsRect = Rect(x: 0, y: 0, w: 0, h: 0)
    private var lastScan = Date.distantPast
    private var scanInFlight = false
    private var running = true
    private var tick = 0
    private var listHeight = 10

    private static let spinner = Array("⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏")

    // MARK: Run loop

    func run() -> Int32 {
        guard isatty(STDIN_FILENO) != 0, isatty(STDOUT_FILENO) != 0 else {
            FileHandle.standardError.write(Data("pid: the TUI needs an interactive terminal – try `pid ls`\n".utf8))
            return 1
        }
        pipe(&wake)
        _ = fcntl(wake[0], F_SETFL, O_NONBLOCK)
        term.enter()
        installSignals()
        startSampling()
        requestScan()
        render()

        var buffer = [UInt8](repeating: 0, count: 8192)
        while running {
            var fds = [pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0),
                       pollfd(fd: wake[0], events: Int16(POLLIN), revents: 0)]
            let animating = !busy.isEmpty || !hasData
            _ = poll(&fds, 2, animating ? 90 : (logPanel != nil ? 250 : 500))

            var dirty = animating
            if fds[1].revents & Int16(POLLIN) != 0 {
                while read(wake[0], &buffer, buffer.count) > 0 {}
                processInbox()
                dirty = true
            }
            if fds[0].revents & Int16(POLLIN) != 0 {
                let n = read(STDIN_FILENO, &buffer, buffer.count)
                if n > 0 {
                    for key in KeyParser.parse(Array(buffer[0..<n])) { handle(key) }
                    dirty = true
                }
            }
            if Date().timeIntervalSince(lastScan) >= 2 { requestScan() }
            if logPanel != nil, Date().timeIntervalSince(lastLogCheck) >= 0.4 {
                lastLogCheck = Date()
                if logPanel?.refresh() == true { dirty = true }
            }
            if let s = status, Date().timeIntervalSince(s.at) > (s.error ? 6 : 3.5) {
                status = nil
                dirty = true
            }
            if dirty {
                tick += 1
                render()
            }
        }
        term.leave()
        return 0
    }

    private func post(_ message: Message) {
        lock.lock()
        inbox.append(message)
        lock.unlock()
        var byte: UInt8 = 1
        _ = write(wake[1], &byte, 1)
    }

    /// Samples CPU/GPU/memory once a second from the start, so the history is filled when the dialog opens.
    private func startSampling() {
        let timer = DispatchSource.makeTimerSource(queue: statsQueue)
        timer.schedule(deadline: .now() + StatsPanel.interval, repeating: StatsPanel.interval, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.post(.stats(self.sampler.sample()))
        }
        timer.resume()
        statsTimer = timer
    }

    private func installSignals() {
        for sig in [SIGWINCH, SIGINT, SIGTERM, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            source.setEventHandler { [weak self] in self?.post(sig == SIGWINCH ? .resize : .quit) }
            source.resume()
            signalSources.append(source)
        }
    }

    private func processInbox() {
        lock.lock()
        let messages = inbox
        inbox.removeAll()
        lock.unlock()
        for m in messages {
            switch m {
            case .snapshot(let snap):
                snapshot = snap
                sort = Settings.groupSort   // picks up a change made in the menu bar app
                hasData = true
                scanInFlight = false
                rebuild()
            case .done(let id, let ok, let error):
                busy[id] = nil
                if let error { setStatus(error, error: true) } else if let ok { setStatus(ok) }
                lastScan = .distantPast
                DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.post(.resize) }
            case .stats(let sample):
                history.append(sample)
            case .resize:
                term.updateSize()
            case .quit:
                running = false
            }
        }
    }

    private func requestScan() {
        guard !scanInFlight else { return }
        scanInFlight = true
        lastScan = Date()
        let options = Settings.scanOptions()
        scanQueue.async { [weak self] in
            guard let self else { return }
            ProcessActions.reapChildren()
            let snap = self.scanner.scan(options: options)
            self.post(.snapshot(snap))
        }
    }

    private func setStatus(_ text: String, error: Bool = false) {
        status = (text, error, Date())
    }

    // MARK: Rows

    private func rebuild() {
        var out: [Row] = []
        let groups = snapshot.groups(matching: search).sorted(by: sort)
        for g in groups {
            out.append(Row(id: "g:" + g.id, kind: .group(g)))
            if collapsed.contains(g.id) && search.isEmpty { continue }
            for t in g.tasks {
                out.append(Row(id: "t:" + t.id, kind: .task(t, g)))
                if expanded.contains(t.id) {
                    for (i, c) in t.children.enumerated() {
                        out.append(Row(id: "c:\(t.id)/\(c.key)", kind: .child(c, t, g, last: i == t.children.count - 1)))
                    }
                }
            }
            out.append(Row(id: "b:" + g.id, kind: .blank))
        }
        let others = Settings.showOtherListeners ? snapshot.others(matching: search) : []
        if !others.isEmpty {
            out.append(Row(id: "oh", kind: .othersHeader(others.count)))
            if othersExpanded || !search.isEmpty {
                for o in others { out.append(Row(id: "o:" + o.id, kind: .other(o))) }
            }
        }
        if case .blank = out.last?.kind { out.removeLast() }
        rows = out

        if let id = selectedID, let idx = rows.firstIndex(where: { $0.id == id }) {
            selectedHint = idx
        } else if !rows.isEmpty {
            var idx = min(selectedHint, rows.count - 1)
            while idx > 0 && !rows[idx].selectable { idx -= 1 }
            if rows[idx].selectable { selectedID = rows[idx].id; selectedHint = idx } else { selectedID = nil }
        } else {
            selectedID = nil
        }
    }

    private var selectedIndex: Int? { rows.firstIndex { $0.id == selectedID } }
    private var selectedRow: Row? { selectedIndex.map { rows[$0] } }

    private func select(_ i: Int) {
        guard rows.indices.contains(i), rows[i].selectable else { return }
        selectedID = rows[i].id
        selectedHint = i
    }

    private func move(_ delta: Int) {
        guard !rows.isEmpty else { return }
        var i = selectedIndex ?? 0
        let step = delta > 0 ? 1 : -1
        for _ in 0..<abs(delta) {
            var j = i + step
            while j >= 0 && j < rows.count && !rows[j].selectable { j += step }
            guard j >= 0 && j < rows.count else { break }
            i = j
        }
        select(i)
    }

    // MARK: Input

    private func handle(_ key: Key) {
        if showHelp {
            showHelp = false
            return
        }
        if let p = pending {
            func confirm() { pending = nil; execute(p) }
            func cancel() { pending = nil; setStatus("Canceled") }
            switch key {
            case .left, .right, .tab, .char("h"), .char("l"): confirmChoice = 1 - confirmChoice
            case .enter, .char(" "): confirmChoice == 0 ? confirm() : cancel()
            case .char(let c) where "yY".contains(c): confirm()
            case .escape, .char("n"), .char("N"), .char("q"): cancel()
            case .ctrl("c"): running = false
            case .mouse(0, let x, let y, true):
                if confirmButtons.indices.contains(0), confirmButtons[0].contains(x - 1, y - 1) { confirm() }
                else if confirmButtons.indices.contains(1), confirmButtons[1].contains(x - 1, y - 1) { cancel() }
            default: break
            }
            return
        }
        if settingsPanel != nil {
            if case .ctrl("c") = key { running = false; return }
            switch settingsPanel?.handle(key) ?? .none {
            case .none: break
            case .close: settingsPanel = nil
            case .changed(let message):
                setStatus(message)
                sort = Settings.groupSort
                lastScan = .distantPast     // hidden commands / helper processes change the scan
                rebuild()
            }
            return
        }
        if logPanel != nil {
            if case .ctrl("c") = key { running = false; return }
            switch logPanel?.handle(key) ?? .none {
            case .none: break
            case .close: logPanel = nil
            case .openExternal:
                if let path = logPanel?.path {
                    do { try ProcessActions.tailLog(path, terminalBundleID: Settings.terminalBundleID); setStatus("Opened output in terminal") }
                    catch { setStatus(error.localizedDescription, error: true) }
                }
            case .restart(let inTerminal):
                if let t = logPanel?.task { restart(t, inTerminal: inTerminal) }
                logPanel = nil
            }
            return
        }
        if showStats {
            switch key {
            case .escape, .enter, .char("m"), .char("q"), .char(" "): showStats = false
            case .ctrl("c"): running = false
            case .mouse(0, let x, let y, true) where !statsRect.contains(x - 1, y - 1): showStats = false
            default: break
            }
            return
        }
        if searching {
            switch key {
            case .enter: searching = false
            case .escape: searching = false; search = ""
            case .backspace: if !search.isEmpty { search.removeLast() }
            case .up: move(-1)
            case .down: move(1)
            case .ctrl("c"): running = false
            case .char(let c): search.append(c)
            default: break
            }
            rebuild()
            return
        }

        switch key {
        case .up, .char("k"): move(-1)
        case .down, .char("j"): move(1)
        case .pageUp, .ctrl("u"): move(-max(1, listHeight - 2))
        case .pageDown, .ctrl("d"): move(max(1, listHeight - 2))
        case .home, .char("g"): if let i = rows.firstIndex(where: \.selectable) { select(i) }
        case .end, .char("G"): if let i = rows.lastIndex(where: \.selectable) { select(i) }
        case .enter, .char(" "): toggle()
        case .right: expand(true)
        case .left: expand(false)
        case .tab: jumpGroup(1)
        case .backtab: jumpGroup(-1)
        case .char(","): settingsPanel = SettingsPanel()
        case .char("z"): toggleAllGroups()
        case .char("s"): cycleSort()
        case .char("m"): showStats = true
        case .char("o"): openPort(nil)
        case .char(let c) where c.isNumber && c != "0": openPort(Int(String(c))! - 1)
        case .char("e"): openEditor()
        case .char("t"): openTerminal()
        case .char("f"): revealFinder()
        case .char("r"): restart(inTerminal: false)
        case .char("R"): restart(inTerminal: true)
        case .char("x"), .char("d"), .delete, .backspace: askKill()
        case .char("X"): askKillAll()
        case .char("l"): openLog()
        case .char("c"): copyCommand()
        case .char("p"): copyPath()
        case .char("H"): hideSelected()
        case .char("a"):
            othersExpanded.toggle()
            rebuild()
        case .char("/"):
            searching = true
        case .char("?"): showHelp = true
        case .ctrl("r"):
            lastScan = .distantPast
            setStatus("Refreshing…")
        case .escape:
            if !search.isEmpty { search = ""; rebuild() }
        case .char("q"), .ctrl("c"): running = false
        case .mouse(let button, let x, let y, let press):
            handleMouse(button: button, x: x - 1, y: y - 1, press: press)
        default: break
        }
    }

    /// x/y are 0-based canvas coordinates.
    private func handleMouse(button: Int, x: Int, y: Int, press: Bool) {
        switch button {
        case 64: move(-3)
        case 65: move(3)
        case 0 where press && y == 0:
            if let chip = statsChip, chip.contains(x) { showStats = true }
        case 0 where press:
            let top = listRect.y + 1
            let idx = scrollTop + (y - top)
            guard listRect.contains(x, y), y >= top, y < top + listHeight,
                  rows.indices.contains(idx), rows[idx].selectable else { return }
            if rows[idx].id == selectedID { toggle() } else { select(idx) }
        default: break
        }
    }

    private func jumpGroup(_ dir: Int) {
        guard let start = selectedIndex else { return }
        var i = start + dir
        while i >= 0 && i < rows.count {
            if case .group = rows[i].kind { select(i); return }
            i += dir
        }
        // wrap around: past the last project → first, before the first → last
        let isGroup: (Row) -> Bool = { if case .group = $0.kind { return true } else { return false } }
        if let wrap = dir > 0 ? rows.firstIndex(where: isGroup) : rows.lastIndex(where: isGroup) { select(wrap) }
    }

    private func toggle() {
        guard let row = selectedRow else { return }
        switch row.kind {
        case .group(let g):
            if collapsed.contains(g.id) { collapsed.remove(g.id) } else { collapsed.insert(g.id) }
        case .task(let t, _):
            guard !t.children.isEmpty else { openPort(nil); return }
            if expanded.contains(t.id) { expanded.remove(t.id) } else { expanded.insert(t.id) }
        case .child(_, let t, _, _):
            expanded.remove(t.id)
            selectedID = "t:" + t.id
        case .othersHeader:
            othersExpanded.toggle()
        case .other:
            openPort(nil)
        case .blank: break
        }
        rebuild()
    }

    /// `s`: A–Z → Z–A → longest running → newest. Saved, so the menu bar app follows along.
    private func cycleSort() {
        sort = sort.next
        Settings.groupSort = sort
        // start at the top so the new order is visible right away
        selectedID = nil
        selectedHint = 0
        scrollTop = 0
        setStatus("Sorted: \(sort.title)  ·  s for next sort order")
        rebuild()
    }

    /// `z`: collapse every project, or expand them all again if they already are.
    private func toggleAllGroups() {
        let ids = snapshot.groups.map(\.id)
        guard !ids.isEmpty else { return }
        let allCollapsed = ids.allSatisfy(collapsed.contains)
        if allCollapsed {
            collapsed.removeAll()
        } else {
            collapsed.formUnion(ids)
            // keep the cursor on the project it was in
            if let row = selectedRow {
                switch row.kind {
                case .task(_, let g), .child(_, _, let g, _): selectedID = "g:" + g.id
                default: break
                }
            }
        }
        setStatus(allCollapsed ? "All projects expanded" : "All projects collapsed  ·  z expands them again")
        rebuild()
    }

    private func expand(_ open: Bool) {
        guard let row = selectedRow else { return }
        switch row.kind {
        case .group(let g):
            if open { collapsed.remove(g.id) } else { collapsed.insert(g.id) }
        case .task(let t, let g):
            if open, !t.children.isEmpty { expanded.insert(t.id) }
            else if !open {
                if expanded.contains(t.id) { expanded.remove(t.id) } else { selectedID = "g:" + g.id }
            }
        case .child(_, let t, _, _):
            if !open { expanded.remove(t.id); selectedID = "t:" + t.id }
        case .othersHeader:
            othersExpanded = open
        case .other:
            if !open { othersExpanded = false; selectedID = "oh" }
        case .blank: break
        }
        rebuild()
    }

    // MARK: Actions

    private var selectedTask: DevTask? {
        guard let row = selectedRow else { return nil }
        switch row.kind {
        case .task(let t, _): return t
        case .child(_, let t, _, _): return t
        default: return nil
        }
    }

    private var selectedFolder: String? {
        guard let row = selectedRow else { return nil }
        switch row.kind {
        case .group(let g): return g.isMisc ? nil : g.path
        case .task(let t, let g), .child(_, let t, let g, _): return g.isMisc ? t.cwd : g.path
        default: return nil
        }
    }

    private var selectedPorts: [PortRef] {
        guard let row = selectedRow else { return [] }
        switch row.kind {
        case .task(let t, _): return t.ports
        case .child(let c, let t, _, _): return t.ports.filter { $0.pid == c.pid }
        case .other(let o): return o.ports
        case .group(let g): return g.tasks.flatMap(\.ports)
        default: return []
        }
    }

    private func openPort(_ index: Int?) {
        let ports = selectedPorts
        guard !ports.isEmpty else { setStatus("No ports", error: true); return }
        let port: PortRef
        if let index {
            guard ports.indices.contains(index) else { setStatus(ports.count == 1 ? "There is only 1 port" : "There are only \(ports.count) ports", error: true); return }
            port = ports[index]
        } else {
            port = ports.first { $0.kind.opensInBrowser } ?? ports[0]
        }
        if port.kind.opensInBrowser {
            ProcessActions.openInBrowser(port: port.port)
            setStatus("Opened http://localhost:\(port.port)")
        } else {
            ProcessActions.copy("localhost:\(port.port)")
            setStatus("Copied localhost:\(port.port)")
        }
    }

    private func openEditor() {
        guard let folder = selectedFolder else { return }
        let id = Settings.editorBundleID
        do {
            try ProcessActions.openInEditor(folder, bundleID: id)
            setStatus("Opened \(Format.abbreviate(folder)) in \(AppCatalog.name(for: id))")
        } catch { setStatus(error.localizedDescription, error: true) }
    }

    private func openTerminal() {
        guard let folder = selectedFolder else { return }
        let id = Settings.terminalBundleID
        do {
            try ProcessActions.openInTerminal(folder, bundleID: id)
            setStatus("Opened \(AppCatalog.name(for: id)) in \(Format.abbreviate(folder))")
        } catch { setStatus(error.localizedDescription, error: true) }
    }

    private func revealFinder() {
        guard let folder = selectedFolder else { return }
        ProcessActions.revealInFinder(folder)
        setStatus("Revealed in Finder")
    }

    private func restart(inTerminal: Bool) {
        guard let row = selectedRow, case .task(let t, _) = row.kind else {
            setStatus("Restart only works for whole entries, not subprocesses", error: true)
            return
        }
        restart(t, inTerminal: inTerminal)
    }

    private func restart(_ t: DevTask, inTerminal: Bool) {
        let terminal = Settings.terminalBundleID
        run(id: t.id, label: "restarting", ok: "Restarted “\(t.label)”\(inTerminal ? " in terminal" : "")") {
            if inTerminal { try ProcessActions.restartInTerminal(t, terminalBundleID: terminal) }
            else { _ = try ProcessActions.restartInBackground(t) }
        }
    }

    private func askKill() {
        guard let row = selectedRow else { return }
        switch row.kind {
        case .task(let t, _): pending = .kill(t)
        case .child(let c, let t, _, _): pending = .killChild(c, t)
        case .group(let g): pending = .killGroup(g)
        case .other(let o): pending = .killOther(o)
        default: break
        }
    }

    private func askKillAll() {
        guard snapshot.taskCount > 0 else { return }
        pending = .killAll
    }

    private func execute(_ p: Pending) {
        switch p {
        case .kill(let t):
            run(id: t.id, label: "killing", ok: "Killed “\(t.label)”") {
                let left = ProcessActions.terminate(root: t.pid, knownMembers: t.memberPids)
                if !left.isEmpty { throw ActionError.stillRunning(left) }
            }
        case .killChild(let c, let t):
            run(id: "\(t.id)/\(c.key)", label: "killing", ok: "Killed PID \(c.pid)") {
                let left = ProcessActions.terminate(root: c.pid)
                if !left.isEmpty { throw ActionError.stillRunning(left) }
            }
        case .killGroup(let g):
            for t in g.tasks { busy[t.id] = "killing" }
            run(id: g.id, label: "killing all", ok: "Killed \(Self.processTrees(g.tasks.count)) in \(g.title)") {
                let left = g.tasks.flatMap { ProcessActions.terminate(root: $0.pid, knownMembers: $0.memberPids) }
                if !left.isEmpty { throw ActionError.stillRunning(left) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 6) { [weak self] in
                for t in g.tasks { self?.post(.done(id: t.id, ok: nil, error: nil)) }
            }
        case .killAll:
            let tasks = snapshot.tasks
            for t in tasks { busy[t.id] = "killing" }
            run(id: "__all__", label: "killing all", ok: "Killed \(Self.processTrees(tasks.count))") {
                let left = tasks.flatMap { ProcessActions.terminate(root: $0.pid, knownMembers: $0.memberPids) }
                if !left.isEmpty { throw ActionError.stillRunning(left) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 8) { [weak self] in
                for t in tasks { self?.post(.done(id: t.id, ok: nil, error: nil)) }
            }
        case .killOther(let o):
            run(id: "o:" + o.id, label: "killing", ok: "Killed \(o.name)") {
                let left = ProcessActions.terminate(pids: o.pids)
                if !left.isEmpty { throw ActionError.stillRunning(left) }
            }
        }
    }

    private func run(id: String, label: String, ok: String, _ work: @escaping () throws -> Void) {
        busy[id] = label
        workQueue.async { [weak self] in
            do {
                try work()
                self?.post(.done(id: id, ok: ok, error: nil))
            } catch {
                self?.post(.done(id: id, ok: nil, error: error.localizedDescription))
            }
        }
    }

    /// `l`: live output of the selected process (or sub-process) in a dialog.
    private func openLog() {
        guard let row = selectedRow else { return }
        switch row.kind {
        case .task(let t, _): logPanel = LogPanel(task: t)
        case .child(let c, let t, _, _): logPanel = LogPanel(task: t, process: c)
        default: setStatus("Select a process to see its output", error: true)
        }
        lastLogCheck = Date()
    }

    private func copyCommand() {
        guard let row = selectedRow else { return }
        switch row.kind {
        case .task(let t, _): ProcessActions.copy(t.root.commandLine)
        case .child(let c, _, _, _): ProcessActions.copy(c.commandLine)
        default: return
        }
        setStatus("Command copied")
    }

    private func copyPath() {
        guard let folder = selectedFolder else { return }
        ProcessActions.copy(folder)
        setStatus("Path copied")
    }

    private func hideSelected() {
        guard let row = selectedRow, case .task(let t, _) = row.kind else { return }
        Settings.hiddenCommands.append(t.root.commandLine)
        setStatus("“\(t.label)” hidden – unhide it in settings (,)")
        lastScan = .distantPast
    }

    // MARK: Rendering

    /// Where the list panel sits (canvas coordinates) — used for mouse hit-testing.
    private var listRect = Rect(x: 0, y: 1, w: 0, h: 0)

    private func render() {
        let W = max(term.width, 30)
        let H = max(term.height, 10)
        var c = Canvas(width: W, height: H)

        drawHeader(&c, W)

        let bodyTop = 1
        let bodyHeight = H - 2
        let side = W >= 112
        let detailW = side ? min(62, max(40, W * 36 / 100)) : 0
        let bottomH = (!side && H >= 30 && selectedRow != nil) ? 10 : 0
        listRect = Rect(x: 0, y: bodyTop, w: W - detailW, h: bodyHeight - bottomH)
        drawList(&c, listRect)
        if side {
            drawDetail(&c, Rect(x: W - detailW, y: bodyTop, w: detailW, h: bodyHeight))
        } else if bottomH > 0 {
            drawDetail(&c, Rect(x: 0, y: bodyTop + bodyHeight - bottomH, w: W, h: bottomH))
        }
        drawFooter(&c, y: H - 1, W, contextual: !side && bottomH == 0)

        if let p = pending {
            c.dim()
            drawConfirm(&c, p)
        } else if showHelp {
            c.dim()
            drawHelp(&c)
        } else if settingsPanel != nil {
            c.dim()
            settingsPanel?.draw(&c)
        } else if logPanel != nil {
            c.dim()
            logPanel?.draw(&c)
        } else if showStats {
            c.dim()
            drawStats(&c)
        }
        term.write(c.render())
    }

    private var spinnerFrame: String { String(Self.spinner[tick % Self.spinner.count]) }

    // MARK: Header & footer

    private func drawHeader(_ c: inout Canvas, _ W: Int) {
        let s = snapshot
        let orphans = s.tasks.filter { $0.launcher == .orphan }.count
        var left = Line()
        left.add(" ")
        left.add(" ◆ pidstop ", Style(fg: 231, bg: Pal.accentBg, bold: true))
        left.add("   ")
        left.add("\(s.taskCount)", .fg(255, bold: true))
        left.add(" running", .fg(Pal.dim))
        left.add("   ")
        left.add("\(s.portCount)", .fg(255, bold: true))
        left.add(" ports", .fg(Pal.dim))
        if orphans > 0 {
            left.add("   ")
            left.add("\(orphans)", .fg(Pal.warn, bold: true))
            left.add(" orphaned", .fg(Pal.warn))
        }

        var right = Line()
        if scanInFlight || !hasData {
            right.add(spinnerFrame, .fg(Pal.accent))
        } else {
            right.add("●", .fg(Pal.green))
        }
        let time = DateFormatter.localizedString(from: s.scannedAt == .distantPast ? Date() : s.scannedAt,
                                                 dateStyle: .none, timeStyle: .medium)
        right.add(" live  \(time) ", .fg(Pal.muted))

        // live load as a clickable chip (m opens the system dialog)
        statsChip = nil
        let room = W - left.width - right.width - 3
        if let chip = [statsChipLine(full: true), statsChipLine(full: false), statsChipLine(full: false, cpuOnly: true)].compactMap({ $0 }).first(where: { $0.width <= room }) {
            let x = W - right.width - 1 - chip.width
            c.line(x, 0, chip, max: chip.width)
            statsChip = x..<(x + chip.width)
        }
        c.line(0, 0, left, max: W - right.width - 1 - (statsChip?.count ?? 0))
        c.lineRight(W, 0, right)
    }

    private func statsChipLine(full: Bool, cpuOnly: Bool = false) -> Line? {
        guard let s = history.latest, !s.cores.isEmpty else { return nil }
        let bg = 236
        var l = Line()
        func value(_ label: String, _ v: Double, _ colors: [Int]) {
            l.add(label, Style(fg: Pal.muted, bg: bg))
            l.add(StatsPanel.percent(v), Style(fg: StatsPanel.color(colors, v), bg: bg, bold: true))
        }
        l.add(" ", Style(bg: bg))
        l.add("CPU ", Style(fg: Pal.muted, bg: bg))
        if full {
            // tiny sparkline of the last seconds
            let blocks = Array("▁▂▃▄▅▆▇█")
            for v in history.series(\.cpu).suffix(6) {
                let i = max(0, min(blocks.count - 1, Int((v * Double(blocks.count - 1)).rounded())))
                l.add(String(blocks[i]), Style(fg: StatsPanel.color(StatsPanel.Colors.heat, v), bg: bg))
            }
            l.add(" ", Style(bg: bg))
        }
        l.add(StatsPanel.percent(s.cpu), Style(fg: StatsPanel.color(StatsPanel.Colors.heat, s.cpu), bg: bg, bold: true))
        if !cpuOnly {
            if let gpu = s.gpu { value("   GPU ", gpu, StatsPanel.Colors.gpu) }
            value("   RAM ", s.memory.fraction, StatsPanel.Colors.heat)
        }
        l.add(" ", Style(bg: bg))
        return l
    }

    private func drawStats(_ c: inout Canvas) {
        let panel = StatsPanel(history: history, info: .current)
        let w = min(c.width - 4, 124)
        let layout = panel.layout(width: w, maxHeight: c.height - 2)
        statsRect = centered(c, w: w, h: layout.height)
        panel.draw(&c, statsRect, layout)
    }

    private func drawFooter(_ c: inout Canvas, y: Int, _ W: Int, contextual: Bool) {
        var line = Line()
        line.add(" ")
        if let s = status {
            line.add(s.error ? "✗ " : "✓ ", .fg(s.error ? Pal.red : Pal.green, bold: true))
            line.add(s.text, .fg(s.error ? Pal.red : Pal.text))
            c.line(0, y, line, max: W)
            return
        }
        let global: [(String, String)] = [("↑↓", "select"), ("⏎", "expand/collapse"), ("z", "collapse all"), ("s", "sort"), ("m", "System"), ("/", "search"), (",", "settings"), ("?", "all keys"), ("q", "quit")]
        for (key, label) in (contextual ? hints() : global) {
            if line.width + key.count + label.count + 4 > W { break }
            line.add(key, .fg(Pal.accent, bold: true))
            line.add(" " + label + "   ", .fg(Pal.muted))
        }
        c.line(0, y, line, max: W)
    }

    // MARK: List panel

    private func drawList(_ c: inout Canvas, _ r: Rect) {
        var title = Line()
        var caption = Line()
        if searching || !search.isEmpty {
            title.add("/ ", .fg(Pal.accent, bold: true))
            title.add(search, .fg(255, bold: true))
            if searching { title.add("▏", .fg(Pal.accent)) }
            caption.add(searching ? "⏎ done · esc discard" : "esc clears search", .fg(Pal.muted))
        } else {
            title.add("Processes", .fg(255, bold: true))
            caption.add(Self.projects(snapshot.groups.count) + "  ·  ", .fg(Pal.muted))
            caption.add("s", .fg(Pal.accent, bold: true))
            caption.add(" " + sort.short, .fg(sort == .nameAscending ? Pal.muted : Pal.text))
        }
        c.box(r, color: Pal.border, title: title, caption: caption)

        let inner = Rect(x: r.x + 1, y: r.y + 1, w: r.w - 2, h: r.h - 2)
        listHeight = max(1, inner.h)
        guard inner.w > 10, inner.h > 0 else { return }

        if rows.isEmpty {
            let y = inner.y + inner.h / 2 - 1
            if !hasData {
                c.text(inner.x + 3, y, spinnerFrame + "  Scanning processes…", .fg(Pal.dim))
            } else if !search.isEmpty {
                c.text(inner.x + 3, y, "Nothing found for “\(search)”", .fg(Pal.dim))
            } else {
                c.text(inner.x + 3, y, "✓ All quiet", .fg(Pal.green, bold: true))
                c.text(inner.x + 3, y + 1, "No dev processes running right now.", .fg(Pal.muted))
            }
            return
        }

        if let idx = selectedIndex {
            if idx < scrollTop { scrollTop = idx }
            if idx >= scrollTop + listHeight { scrollTop = idx - listHeight + 1 }
            // keep the group header visible when the first task of a group is selected
            if idx == scrollTop + 1, idx > 0, case .group = rows[idx - 1].kind { scrollTop = max(0, idx - 1) }
        }
        scrollTop = max(0, min(scrollTop, rows.count - listHeight))

        let portsW = portsColumnWidth(inner.w)
        for i in 0..<listHeight {
            let ri = scrollTop + i
            guard ri < rows.count else { break }
            drawRow(&c, rows[ri], Rect(x: inner.x, y: inner.y + i, w: inner.w, h: 1),
                    selected: rows[ri].id == selectedID, portsW: portsW)
        }

        if rows.count > listHeight {
            let thumb = max(1, listHeight * listHeight / rows.count)
            let start = (listHeight - thumb) * scrollTop / max(1, rows.count - listHeight)
            for i in 0..<thumb { c.put(r.x + r.w - 1, inner.y + start + i, "┃", .fg(Pal.muted)) }
        }
    }

    /// One shared ports column so the ports line up across rows.
    private func portsColumnWidth(_ w: Int) -> Int {
        guard w >= 44 else { return 0 }
        let needed = rows.reduce(0) { best, row in
            guard case .task(let t, _) = row.kind else { return best }
            return max(best, t.ports.reduce(0) { $0 + ":\($1.port)".count + 1 })
        }
        return min(needed, max(10, w * 30 / 100), 26)
    }

    private func drawRow(_ c: inout Canvas, _ row: Row, _ r: Rect, selected: Bool, portsW: Int) {
        if case .blank = row.kind { return }
        if selected {
            c.fill(r, bg: Pal.selBg)
            c.put(r.x, r.y, "▌", .fg(Pal.accent, bold: true))
        }
        let x0 = r.x + 2
        let right = r.x + r.w - 1

        switch row.kind {
        case .blank:
            return

        case .group(let g):
            let isCollapsed = collapsed.contains(g.id) && search.isEmpty
            var line = Line()
            line.add(isCollapsed ? "▸ " : "▾ ", .fg(Pal.muted))
            line.add(g.title, .fg(255, bold: true))
            if let b = g.branch {
                line.add("  ⎇ " + b, .fg(g.isWorktree ? Pal.teal : Pal.blue))
            }
            var tail = Line()
            if let b = busy[g.id] {
                tail.add(spinnerFrame + " " + b, .fg(Pal.yellow))
            } else if isCollapsed {
                tail.add("\(g.tasks.count) hidden", .fg(Pal.muted))
            }
            c.line(x0, r.y, line, max: right - x0 - tail.width - 1)
            c.lineRight(right, r.y, tail)

        case .task(let t, _):
            drawTask(&c, t, r, selected: selected, portsW: portsW)

        case .child(let child, let t, _, let last):
            var line = Line()
            line.add("    " + (last ? "└ " : "├ "), .fg(Pal.border + 2))
            line.add(Classifier.label(for: child), .fg(selected ? 255 : Pal.dim))
            for p in child.uniquePorts {
                line.add("  :\(p)", .fg(portColor(t.ports.first { $0.port == p }?.kind ?? .http)))
            }
            var tail = Line()
            if let b = busy["\(t.id)/\(child.key)"] { tail.add(spinnerFrame + " " + b + "  ", .fg(Pal.yellow)) }
            tail.add("pid \(child.pid)", .fg(Pal.border + 3))
            c.line(x0, r.y, line, max: right - x0 - tail.width - 2)
            c.lineRight(right, r.y, tail)

        case .othersHeader(let n):
            var line = Line()
            line.add((othersExpanded || !search.isEmpty) ? "▾ " : "▸ ", .fg(Pal.muted))
            line.add("Other listeners", .fg(Pal.text, bold: true))
            line.add("  apps with open ports", .fg(Pal.muted))
            var tail = Line()
            tail.add("\(n)", .fg(Pal.muted))
            c.line(x0, r.y, line, max: right - x0 - tail.width - 1)
            c.lineRight(right, r.y, tail)

        case .other(let o):
            var line = Line()
            line.add("  ○ ", .fg(Pal.muted))
            line.add(o.name, .fg(selected ? 255 : Pal.text))
            if o.pids.count > 1 { line.add(" ×\(o.pids.count)", .fg(Pal.muted)) }
            line.add("   ")
            for p in o.ports.prefix(6) { line.add(":\(p.port) ", .fg(portColor(p.kind))) }
            if o.ports.count > 6 { line.add("+\(o.ports.count - 6)", .fg(Pal.muted)) }
            var tail = Line()
            if let b = busy["o:" + o.id] { tail.add(spinnerFrame + " " + b, .fg(Pal.yellow)) }
            c.line(x0, r.y, line, max: right - x0 - tail.width - 1)
            c.lineRight(right, r.y, tail)
        }
    }

    private func drawTask(_ c: inout Canvas, _ t: DevTask, _ r: Rect, selected: Bool, portsW: Int) {
        var x = r.x + 4
        var right = r.x + r.w - 1
        let w = r.w

        // status dot
        if busy[t.id] != nil {
            c.put(x, r.y, Character(spinnerFrame), .fg(Pal.yellow, bold: true))
        } else if t.launcher == .orphan {
            c.put(x, r.y, "○", .fg(Pal.warn, bold: true))
        } else {
            c.put(x, r.y, "●", .fg(iconColor(t.tags, hasPorts: !t.ports.isEmpty)))
        }
        x += 2

        // right-hand columns, from the edge inwards
        if w >= 40 {
            let up = Format.uptimeShort(since: t.root.startTime)
            c.text(right - up.count, r.y, up, .fg(selected ? Pal.text : Pal.muted))
            right -= 8
        }
        if w >= 58 {
            var flag = Line()
            if let b = busy[t.id] {
                flag.add(b + "…", .fg(Pal.yellow, bold: true))
            } else if t.cwdMissing {
                flag.add("folder gone", .fg(Pal.red))
            } else if t.cpuPercent >= 10 {
                flag.add("CPU \(Int(t.cpuPercent.rounded()))%", .fg(t.cpuPercent >= 50 ? Pal.red : Pal.yellow, bold: t.cpuPercent >= 50))
            } else if t.launcher == .orphan {
                flag.add("orphaned", .fg(179))
            }
            c.line(right - 10, r.y, flag, max: 11)
            right -= 12
        }
        if portsW > 0 {
            var ports = Line()
            appendPorts(t.ports, to: &ports, room: portsW)
            right -= portsW + 1
            c.line(right + 1, r.y, ports, max: portsW)
        }

        var label = Line()
        if !t.children.isEmpty { label.add(expanded.contains(t.id) ? "▾ " : "▸ ", .fg(Pal.border + 3)) }
        label.add(t.label, selected ? .fg(255, bold: true) : .fg(Pal.text))
        c.line(x, r.y, label, max: right - x - 1)
    }

    private func appendPorts(_ ports: [PortRef], to line: inout Line, room: Int) {
        var used = 0
        for (i, p) in ports.enumerated() {
            let token = ":\(p.port)"
            let remaining = ports.count - i
            let reserve = remaining > 1 ? 4 : 0
            if used + token.count + reserve > room && i > 0 {
                line.add("+\(remaining)", .fg(Pal.muted))
                return
            }
            line.add(token, .fg(portColor(p.kind), bold: p.kind.opensInBrowser))
            line.add(" ")
            used += token.count + 1
        }
    }

    // MARK: Detail panel

    private func drawDetail(_ c: inout Canvas, _ r: Rect) {
        let innerW = r.w - 4
        let (title, body, actions) = detailContent(width: innerW)
        var titleLine = Line()
        titleLine.add(title, .fg(Pal.accent, bold: true))
        c.box(r, color: Pal.border, title: titleLine)
        guard innerW > 8, r.h > 3 else { return }

        // actions pinned to the bottom
        var actionRows: [Line] = []
        var current = Line()
        for (key, label) in actions {
            let w = key.count + label.count + 4
            if current.width > 0 && current.width + w > innerW {
                actionRows.append(current)
                current = Line()
            }
            current.add(key, .fg(Pal.accent, bold: true))
            current.add(" " + label + "   ", .fg(Pal.muted))
        }
        if current.width > 0 { actionRows.append(current) }

        let bottom = r.y + r.h - 1
        let actionTop = bottom - actionRows.count
        for (i, l) in actionRows.enumerated() where actionTop + i > r.y {
            c.line(r.x + 2, actionTop + i, l, max: innerW)
        }
        if !actionRows.isEmpty, actionTop - 1 > r.y + 1 {
            c.text(r.x + 2, actionTop - 1, String(repeating: "─", count: innerW), .fg(Pal.border - 1))
        }

        var y = r.y + 2
        let limit = actionRows.isEmpty ? bottom : actionTop - 2
        if r.h < 14 { y = r.y + 1 }   // compact (bottom panel)
        for l in body {
            guard y < limit else { break }
            c.line(r.x + 2, y, l, max: innerW)
            y += 1
        }
    }

    private func detailContent(width: Int) -> (String, [Line], [(String, String)]) {
        func kv(_ key: String, _ value: String, _ color: Int = Pal.text) -> Line {
            var l = Line()
            l.add(key.padded(12), .fg(Pal.muted))
            l.add(value, .fg(color))
            return l
        }
        func heading(_ text: String) -> Line {
            var l = Line()
            l.add(text.uppercased(), .fg(Pal.muted, bold: true))
            return l
        }
        func path(_ p: String) -> String { Format.abbreviate(p).truncatedHead(max(8, width - 12)) }
        func portLines(_ ports: [PortRef]) -> [Line] {
            ports.prefix(9).enumerated().map { i, p in
                var l = Line()
                l.add("\(i + 1)  ", .fg(Pal.border + 3))
                l.add(":\(p.port)".padded(8), .fg(portColor(p.kind), bold: true))
                l.add(String(p.ownerLabel.split(separator: " ").first ?? "").padded(14), .fg(Pal.dim))
                if p.scope == .any { l.add("LAN", .fg(Pal.muted)) }
                return l
            }
        }

        guard let row = selectedRow else {
            var l = Line()
            l.add("Nothing selected", .fg(Pal.muted))
            return ("Details", [l], [])
        }

        switch row.kind {
        case .task(let t, let g):
            var body: [Line] = []
            body.append(kv("Folder", path(t.cwd) + (t.cwdMissing ? " (deleted)" : ""), t.cwdMissing ? Pal.red : Pal.text))
            if let b = g.branch { body.append(kv("Branch", b + (g.isWorktree ? "  · Worktree" : ""), g.isWorktree ? Pal.teal : Pal.blue)) }
            let (lt, lc) = launcherText(t.launcher)
            body.append(kv("Started by", t.launcher == .orphan ? "orphaned – terminal closed" : lt, lc))
            body.append(kv("Running for", Format.uptime(since: t.root.startTime)))
            var load = Format.bytes(t.residentBytes)
            if t.cpuPercent >= 0.5 { load += "  ·  CPU \(Format.cpu(t.cpuPercent))" }
            if t.processCount > 1 { load += "  ·  \(Format.processes(t.processCount))" }
            body.append(kv("Load", load))
            if !t.tags.isEmpty { body.append(kv("Detected", t.tags.joined(separator: ", "), Pal.dim)) }
            if let log = t.logPath { body.append(kv("Output", path(log), Pal.dim)) }
            if !t.ports.isEmpty {
                body.append(Line())
                body.append(heading("Ports"))
                body += portLines(t.ports)
            }
            body.append(Line())
            body.append(heading("Command"))
            body += wrap(t.root.commandLine, width: width, maxLines: 3).map { var l = Line(); l.add($0, .fg(Pal.dim)); return l }

            var actions: [(String, String)] = []
            if !t.ports.isEmpty { actions.append(("o", "Browser")) }
            actions += [("e", "Editor"), ("t", "Terminal"), ("r", "restart"), ("R", "in terminal"), ("x", "kill")]
            if t.logPath != nil { actions.append(("l", "output")) }
            if !t.children.isEmpty { actions.append(("⏎", expanded.contains(t.id) ? "collapse" : "subprocesses")) }
            return (t.label, body, actions)

        case .child(let child, let t, _, _):
            var body: [Line] = []
            body.append(kv("PID", "\(child.pid)  ·  part of “\(t.label)”"))
            body.append(kv("Folder", path(child.cwd)))
            body.append(kv("Memory", Format.bytes(child.residentBytes)))
            let ports = t.ports.filter { $0.pid == child.pid }
            if !ports.isEmpty {
                body.append(Line())
                body.append(heading("Ports"))
                body += portLines(ports)
            }
            body.append(Line())
            body.append(heading("Command"))
            body += wrap(child.commandLine, width: width, maxLines: 4).map { var l = Line(); l.add($0, .fg(Pal.dim)); return l }
            var actions: [(String, String)] = []
            if !ports.isEmpty { actions.append(("o", "Browser")) }
            actions += [("x", "kill only this one"), ("←", "back")]
            return (Classifier.label(for: child), body, actions)

        case .group(let g):
            var body: [Line] = []
            if !g.isMisc { body.append(kv("Path", path(g.path))) }
            if let b = g.branch { body.append(kv("Branch", b + (g.isWorktree ? "  · Worktree" : ""), g.isWorktree ? Pal.teal : Pal.blue)) }
            body.append(Line())
            body.append(heading("Running here"))
            for t in g.tasks {
                var l = Line()
                l.add(t.launcher == .orphan ? "○ " : "● ", .fg(t.launcher == .orphan ? Pal.warn : iconColor(t.tags, hasPorts: !t.ports.isEmpty)))
                l.add(t.label.truncatedTail(max(8, width - 16)), .fg(Pal.text))
                if let p = t.ports.first { l.add("  :\(p.port)", .fg(portColor(p.kind))) }
                if t.ports.count > 1 { l.add(" +\(t.ports.count - 1)", .fg(Pal.muted)) }
                body.append(l)
            }
            var actions: [(String, String)] = []
            if !g.isMisc { actions += [("e", "Editor"), ("t", "Terminal"), ("f", "Finder")] }
            actions += [("x", g.tasks.count > 1 ? "kill all" : "kill"), ("⏎", "expand/collapse")]
            return (g.title + (g.branch.map { " · \($0)" } ?? ""), body, actions)

        case .other(let o):
            var body: [Line] = []
            body.append(kv("PIDs", o.pids.map(String.init).joined(separator: ", ")))
            if let b = o.bundlePath { body.append(kv("App", path(b))) }
            body.append(Line())
            body.append(heading("Ports"))
            body += portLines(o.ports)
            return (o.name, body, [("o", "open port"), ("x", "kill")])

        case .othersHeader:
            let body = wrap("Apps and helper processes with open ports that aren't dev processes.", width: width, maxLines: 3)
                .map { var l = Line(); l.add($0, .fg(Pal.dim)); return l }
            return ("Other listeners", body, [("⏎", "expand/collapse"), ("a", "expand/collapse")])

        case .blank:
            return ("Details", [], [])
        }
    }

    private func wrap(_ text: String, width: Int, maxLines: Int) -> [String] {
        guard width > 4 else { return [] }
        var out: [String] = []
        var rest = Substring(text)
        while !rest.isEmpty && out.count < maxLines {
            if rest.count <= width {
                out.append(String(rest))
                rest = ""
                break
            }
            var cut = rest.prefix(width)
            if let space = cut.lastIndex(of: " "), cut.distance(from: cut.startIndex, to: space) > width / 2 {
                cut = rest[rest.startIndex..<space]
            }
            out.append(String(cut))
            rest = rest[cut.endIndex...].drop { $0 == " " }
        }
        if !rest.isEmpty, let last = out.popLast() {
            out.append(String(last.prefix(width - 1)) + "…")
        }
        return out
    }

    private func hints() -> [(String, String)] {
        guard let row = selectedRow else { return [("/", "search"), ("?", "help"), ("q", "quit")] }
        switch row.kind {
        case .group:
            return [("⏎", "expand/collapse"), ("z", "collapse all"), ("e", "Editor"), ("t", "Terminal"), ("x", "kill all"), ("?", "more")]
        case .task:
            return [("o", "Browser"), ("e", "Editor"), ("r", "restart"), ("x", "kill"), ("/", "search"), ("?", "more")]
        case .child:
            return [("o", "Browser"), ("x", "kill only this one"), ("←", "back"), ("?", "more")]
        case .other, .othersHeader:
            return [("a", "expand/collapse"), ("o", "open port"), ("x", "kill"), ("?", "more")]
        case .blank:
            return []
        }
    }

    // MARK: Dialogs

    private func centered(_ c: Canvas, w: Int, h: Int) -> Rect {
        let w = min(w, c.width - 4), h = min(h, c.height - 2)
        return Rect(x: (c.width - w) / 2, y: max(1, (c.height - h) / 2), w: w, h: h)
    }

    private func drawConfirm(_ c: inout Canvas, _ p: Pending) {
        let (headline, detail) = confirmText(p)
        let r = centered(c, w: max(66, min(76, headline.count + 10)), h: 9)
        c.fill(r, bg: Pal.modalBg)
        var title = Line()
        title.add("Kill?", .fg(Pal.red, bold: true))
        c.box(r, color: Pal.red, title: title)
        c.text(r.x + 3, r.y + 2, headline, .fg(255, bold: true), max: r.w - 6)
        c.text(r.x + 3, r.y + 3, detail, .fg(Pal.dim), max: r.w - 6)
        // two buttons, ← → switches, ⏎ confirms the highlighted one
        let labels = ["  Kill  ", "  Cancel  "]
        let styles = [
            confirmChoice == 0 ? Style(fg: 231, bg: 160, bold: true) : Style(fg: Pal.red, bg: 238),
            confirmChoice == 1 ? Style(fg: 235, bg: 252, bold: true) : Style(fg: 250, bg: 238),
        ]
        let by = r.y + r.h - 4
        var bx = r.x + 3
        confirmButtons = []
        for (label, style) in zip(labels, styles) {
            c.text(bx, by, label, style)
            confirmButtons.append(Rect(x: bx, y: by, w: label.count, h: 1))
            bx += label.count + 2
        }
        var hint = Line()
        for (key, label) in [("← →", "select"), ("⏎", "confirm"), ("y", "kill now"), ("esc", "cancel")] {
            hint.add(key, .fg(Pal.accent, bold: true))
            hint.add(" " + label + "   ", .fg(Pal.muted))
        }
        c.line(r.x + 3, r.y + r.h - 2, hint, max: r.w - 6)
    }

    private func confirmText(_ p: Pending) -> (String, String) {
        switch p {
        case .kill(let t):
            let ports = t.ports.prefix(4).map { ":\($0.port)" }.joined(separator: " ")
            return (t.label, Format.processes(t.processCount) + (ports.isEmpty ? "" : "  ·  " + ports) + "  ·  " + Format.abbreviate(t.cwd))
        case .killChild(let child, let t):
            return (Classifier.label(for: child), "only PID \(child.pid) – the rest of “\(t.label)” keeps running")
        case .killGroup(let g):
            return ("Everything in \(g.title)\(g.branch.map { " · \($0)" } ?? "")", (g.tasks.count == 1 ? "1 entry: " : "\(g.tasks.count) entries: ") + g.tasks.map(\.label).joined(separator: ", "))
        case .killAll:
            return (snapshot.taskCount == 1 ? "1 dev process" : "All \(snapshot.taskCount) dev processes", "in \(Self.projects(snapshot.groups.count)) – really everything")
        case .killOther(let o):
            return (o.name, Format.processes(o.pids.count) + "  ·  " + o.ports.prefix(4).map { ":\($0.port)" }.joined(separator: " "))
        }
    }

    private func drawHelp(_ c: inout Canvas) {
        let nav: [(String, String)] = [
            ("↑↓  j k", "select"), ("⏎  ␣", "expand / collapse"), ("← →", "collapse / expand"), ("z", "expand/collapse all"), ("s", "sort (A–Z, newest…)"), ("m", "CPU, GPU & memory"),
            ("Tab ⇧Tab", "next / previous project"), ("/", "search"), ("a", "other listeners"),
            (",", "settings & hidden items"), ("Ctrl-R", "rescan now"), ("Mouse", "click & scroll"), ("q", "quit"),
        ]
        let act: [(String, String)] = [
            ("o", "open in browser"), ("1 … 9", "open nth port"), ("e", "open in editor"),
            ("t  f", "Terminal / Finder"), ("r", "restart"), ("R", "restart in terminal"),
            ("x", "kill"), ("X", "kill all"), ("l", "view live output"),
            ("c  p", "copy command / path"), ("H", "hide command"),
        ]
        let twoColumns = c.width >= 80
        let rowsNeeded = twoColumns ? max(nav.count, act.count) : nav.count + act.count + 2
        let r = centered(c, w: twoColumns ? 76 : 44, h: rowsNeeded + 6)
        c.fill(r, bg: Pal.modalBg)
        var title = Line()
        title.add("Keyboard shortcuts", .fg(Pal.accent, bold: true))
        var caption = Line()
        caption.add("press any key to close", .fg(Pal.muted))
        c.box(r, color: Pal.border + 3, title: title, caption: caption)

        func column(_ x: Int, _ y: Int, _ heading: String, _ items: [(String, String)], width: Int) -> Int {
            var y = y
            c.text(x, y, heading.uppercased(), .fg(Pal.muted, bold: true))
            y += 1
            for (key, desc) in items where y < r.y + r.h - 1 {
                c.text(x, y, key, .fg(Pal.accent, bold: true))
                c.text(x + 10, y, desc, .fg(Pal.text), max: width - 10)
                y += 1
            }
            return y
        }
        if twoColumns {
            let colW = (r.w - 8) / 2
            _ = column(r.x + 3, r.y + 2, "Navigation", nav, width: colW)
            _ = column(r.x + 5 + colW, r.y + 2, "Actions", act, width: colW)
        } else {
            let y = column(r.x + 3, r.y + 2, "Navigation", nav, width: r.w - 6)
            _ = column(r.x + 3, y + 1, "Actions", act, width: r.w - 6)
        }
    }

    // MARK: Helpers

    private static func projects(_ n: Int) -> String { n == 1 ? "1 project" : "\(n) projects" }
    private static func processTrees(_ n: Int) -> String { n == 1 ? "1 process tree" : "\(n) process trees" }

    private func portColor(_ kind: PortKind) -> Int {
        switch kind {
        case .http: return Pal.blue
        case .service: return Pal.purple
        case .debug: return Pal.orange
        }
    }

    private func launcherText(_ l: Launcher) -> (String, Int) {
        switch l {
        case .orphan: return ("⚠ orphaned", Pal.warn)
        case .agent(let n), .agentTool(let n): return ("✦ " + n, Pal.pink)
        case .terminal(let n): return (n, Pal.dim)
        case .editorTerminal(let n), .editor(let n): return (n, Pal.blue)
        case .app(let n): return (n, Pal.dim)
        case .pidstop: return ("◆ Pidstop", Pal.green)
        case .gitHook: return ("git", Pal.dim)
        }
    }

    private func iconColor(_ tags: [String], hasPorts: Bool) -> Int {
        for tag in tags {
            switch tag {
            case "Vite": return 141
            case "Next.js": return 255
            case "Ionic", "Capacitor", "Expo", "React Native", "Metro": return 75
            case "Electron": return 80
            case "Headless Browser", "Playwright": return 215
            case "http.server", "Django", "Flask", "Uvicorn": return 222
            case "MongoDB": return 114
            case "Redis": return 203
            case "MinIO": return 211
            case "ADB", "Tizen SDB": return 120
            case "SSH tunnel": return 105
            default: continue
            }
        }
        return hasPorts ? 250 : 243
    }
}
