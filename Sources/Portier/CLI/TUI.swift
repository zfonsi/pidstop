import AppKit
import Darwin
import Foundation

/// Full-screen, live-updating terminal UI (`portier`).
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
        case resize
        case quit
    }

    // MARK: State

    private let term = Terminal()
    private let scanner = ProcessScanner()
    private let scanQueue = DispatchQueue(label: "portier.tui.scan", qos: .userInitiated)
    private let workQueue = DispatchQueue(label: "portier.tui.work", qos: .userInitiated, attributes: .concurrent)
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
    private var search = ""
    private var searching = false
    private var pending: Pending?
    private var status: (text: String, error: Bool, at: Date)?
    private var busy: [String: String] = [:]
    private var showHelp = false
    private var lastScan = Date.distantPast
    private var scanInFlight = false
    private var running = true
    private var tick = 0
    private var listTop = 3
    private var listHeight = 10

    private static let spinner = Array("⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏")

    // MARK: Run loop

    func run() -> Int32 {
        guard isatty(STDIN_FILENO) != 0, isatty(STDOUT_FILENO) != 0 else {
            FileHandle.standardError.write(Data("portier: die TUI braucht ein interaktives Terminal – probier `portier ls`\n".utf8))
            return 1
        }
        pipe(&wake)
        _ = fcntl(wake[0], F_SETFL, O_NONBLOCK)
        term.enter()
        installSignals()
        requestScan()
        render()

        var buffer = [UInt8](repeating: 0, count: 8192)
        while running {
            var fds = [pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0),
                       pollfd(fd: wake[0], events: Int16(POLLIN), revents: 0)]
            let animating = !busy.isEmpty || !hasData
            _ = poll(&fds, 2, animating ? 90 : 500)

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
                hasData = true
                scanInFlight = false
                rebuild()
            case .done(let id, let ok, let error):
                busy[id] = nil
                if let error { setStatus(error, error: true) } else if let ok { setStatus(ok) }
                lastScan = .distantPast
                DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.post(.resize) }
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
        let groups = snapshot.groups(matching: search)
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
            pending = nil
            if case .char(let c) = key, "yYjJ".contains(c) { execute(p) } else { setStatus("Abgebrochen") }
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
            setStatus("Aktualisiere …")
        case .escape:
            if !search.isEmpty { search = ""; rebuild() }
        case .char("q"), .ctrl("c"): running = false
        case .mouse(let button, _, let y, let press):
            handleMouse(button: button, y: y, press: press)
        default: break
        }
    }

    private func handleMouse(button: Int, y: Int, press: Bool) {
        switch button {
        case 64: move(-3)
        case 65: move(3)
        case 0 where press:
            let idx = scrollTop + (y - listTop)
            guard y >= listTop, y < listTop + listHeight, rows.indices.contains(idx), rows[idx].selectable else { return }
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
        if let first = rows.firstIndex(where: { if case .group = $0.kind { return true } else { return false } }) { select(first) }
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
        guard !ports.isEmpty else { setStatus("Keine Ports", error: true); return }
        let port: PortRef
        if let index {
            guard ports.indices.contains(index) else { setStatus("Es gibt nur \(ports.count) Ports", error: true); return }
            port = ports[index]
        } else {
            port = ports.first { $0.kind.opensInBrowser } ?? ports[0]
        }
        if port.kind.opensInBrowser {
            ProcessActions.openInBrowser(port: port.port)
            setStatus("http://localhost:\(port.port) geöffnet")
        } else {
            ProcessActions.copy("localhost:\(port.port)")
            setStatus("localhost:\(port.port) kopiert")
        }
    }

    private func openEditor() {
        guard let folder = selectedFolder else { return }
        let id = Settings.editorBundleID
        do {
            try ProcessActions.openInEditor(folder, bundleID: id)
            setStatus("\(Format.abbreviate(folder)) in \(AppCatalog.name(for: id)) geöffnet")
        } catch { setStatus(error.localizedDescription, error: true) }
    }

    private func openTerminal() {
        guard let folder = selectedFolder else { return }
        let id = Settings.terminalBundleID
        do {
            try ProcessActions.openInTerminal(folder, bundleID: id)
            setStatus("\(AppCatalog.name(for: id)) in \(Format.abbreviate(folder)) geöffnet")
        } catch { setStatus(error.localizedDescription, error: true) }
    }

    private func revealFinder() {
        guard let folder = selectedFolder else { return }
        ProcessActions.revealInFinder(folder)
        setStatus("Im Finder gezeigt")
    }

    private func restart(inTerminal: Bool) {
        guard let row = selectedRow, case .task(let t, _) = row.kind else {
            setStatus("Neustart geht nur für ganze Einträge (nicht für Unterprozesse)", error: true)
            return
        }
        let terminal = Settings.terminalBundleID
        run(id: t.id, label: "startet neu", ok: "„\(t.label)“ \(inTerminal ? "im Terminal " : "")neu gestartet") {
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
            run(id: t.id, label: "beende", ok: "„\(t.label)“ beendet") {
                let left = ProcessActions.terminate(root: t.pid, knownMembers: t.memberPids)
                if !left.isEmpty { throw ActionError.stillRunning(left) }
            }
        case .killChild(let c, let t):
            run(id: "\(t.id)/\(c.key)", label: "beende", ok: "PID \(c.pid) beendet") {
                let left = ProcessActions.terminate(root: c.pid)
                if !left.isEmpty { throw ActionError.stillRunning(left) }
            }
        case .killGroup(let g):
            for t in g.tasks { busy[t.id] = "beende" }
            run(id: g.id, label: "beende alle", ok: "\(g.tasks.count) Prozessbäume in \(g.title) beendet") {
                let left = g.tasks.flatMap { ProcessActions.terminate(root: $0.pid, knownMembers: $0.memberPids) }
                if !left.isEmpty { throw ActionError.stillRunning(left) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 6) { [weak self] in
                for t in g.tasks { self?.post(.done(id: t.id, ok: nil, error: nil)) }
            }
        case .killAll:
            let tasks = snapshot.tasks
            for t in tasks { busy[t.id] = "beende" }
            run(id: "__all__", label: "beende alle", ok: "\(tasks.count) Prozessbäume beendet") {
                let left = tasks.flatMap { ProcessActions.terminate(root: $0.pid, knownMembers: $0.memberPids) }
                if !left.isEmpty { throw ActionError.stillRunning(left) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 8) { [weak self] in
                for t in tasks { self?.post(.done(id: t.id, ok: nil, error: nil)) }
            }
        case .killOther(let o):
            run(id: "o:" + o.id, label: "beende", ok: "\(o.name) beendet") {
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

    private func openLog() {
        guard let t = selectedTask, let log = t.logPath else {
            setStatus("Logs gibt es nur für Prozesse, die Portier neu gestartet hat", error: true)
            return
        }
        do { try ProcessActions.tailLog(log, terminalBundleID: Settings.terminalBundleID); setStatus("Log geöffnet") }
        catch { setStatus(error.localizedDescription, error: true) }
    }

    private func copyCommand() {
        guard let row = selectedRow else { return }
        switch row.kind {
        case .task(let t, _): ProcessActions.copy(t.root.commandLine)
        case .child(let c, _, _, _): ProcessActions.copy(c.commandLine)
        default: return
        }
        setStatus("Befehl kopiert")
    }

    private func copyPath() {
        guard let folder = selectedFolder else { return }
        ProcessActions.copy(folder)
        setStatus("Pfad kopiert")
    }

    private func hideSelected() {
        guard let row = selectedRow, case .task(let t, _) = row.kind else { return }
        Settings.hiddenCommands.append(t.root.commandLine)
        setStatus("„\(t.label)“ ausgeblendet (in der Menüleisten-App wieder einblendbar)")
        lastScan = .distantPast
    }

    // MARK: Rendering

    private func render() {
        let W = max(term.width, 20)
        let H = max(term.height, 8)
        var lines: [String] = []

        lines.append(headerLine(W))
        lines.append(subHeaderLine(W))

        let detailHeight = (H >= 28 && !showHelp && selectedRow != nil) ? 7 : 0
        let footerHeight = 2
        listTop = 3
        listHeight = max(1, H - 2 - footerHeight - detailHeight)

        if showHelp {
            lines += helpLines(W, height: listHeight)
        } else {
            lines += listLines(W)
        }
        if detailHeight > 0 { lines += detailLines(W, height: detailHeight) }
        lines += footerLines(W)

        var out = "\u{1b}[?2026h\u{1b}[H"
        for (i, line) in lines.prefix(H).enumerated() {
            out += line
            if i < min(lines.count, H) - 1 { out += "\r\n" }
        }
        out += "\u{1b}[?2026l"
        term.write(out)
    }

    private func headerLine(_ W: Int) -> String {
        var left = Line()
        left.add(" ")
        left.add(" ◆ PORTIER ", Style(fg: 255, bg: Pal.accentBg, bold: true))
        left.add("  ")
        let s = snapshot
        let orphans = s.tasks.filter { $0.launcher == .orphan }.count
        left.add("\(s.taskCount) Prozessbäume", .fg(Pal.text, bold: true))
        left.add(" · \(s.portCount) Ports · \(s.groups.count) Projekte", .fg(Pal.dim))
        if orphans > 0 { left.add(" · \(orphans) verwaist", .fg(Pal.warn)) }

        var right = Line()
        if scanInFlight || !hasData {
            right.add(String(Self.spinner[tick % Self.spinner.count]) + " ", .fg(Pal.accent))
        } else {
            right.add("● ", .fg(Pal.green))
        }
        let time = DateFormatter.localizedString(from: snapshot.scannedAt == .distantPast ? Date() : snapshot.scannedAt,
                                                 dateStyle: .none, timeStyle: .medium)
        right.add("live · \(time) ", .fg(Pal.dim))

        return compose(left, right, W)
    }

    private func subHeaderLine(_ W: Int) -> String {
        var line = Line()
        if searching || !search.isEmpty {
            line.add(" / ", Style(fg: 255, bg: Pal.accentBg, bold: true))
            line.add(" " + search, .fg(255, bold: true))
            if searching { line.add("█", .fg(Pal.accent)) }
            line.add(searching ? "   ⏎ übernehmen · esc verwerfen" : "   esc löscht die Suche", .fg(Pal.dim))
            return line.render(width: W)
        }
        line.add(String(repeating: "─", count: W), .fg(Pal.faint))
        return line.render(width: W)
    }

    private func listLines(_ W: Int) -> [String] {
        var out: [String] = []
        if rows.isEmpty {
            var msg = Line()
            if !hasData {
                msg.add("   " + String(Self.spinner[tick % Self.spinner.count]) + " Scanne Prozesse …", .fg(Pal.dim))
            } else if !search.isEmpty {
                msg.add("   Nichts gefunden für „\(search)“", .fg(Pal.dim))
            } else {
                msg.add("   ✓ Alles ruhig – keine Dev-Prozesse", .fg(Pal.green, bold: true))
            }
            out.append("")
            out.append(msg.render(width: W))
            while out.count < listHeight { out.append(Line().render(width: W)) }
            return out
        }

        if let idx = selectedIndex {
            if idx < scrollTop { scrollTop = idx }
            if idx >= scrollTop + listHeight { scrollTop = idx - listHeight + 1 }
            // keep the group header visible when at the top of a group
            if idx == scrollTop + 1, idx > 0, case .group = rows[idx - 1].kind { scrollTop = max(0, idx - 1) }
        }
        scrollTop = max(0, min(scrollTop, rows.count - listHeight))

        let scrollable = rows.count > listHeight
        let contentWidth = scrollable ? W - 1 : W
        let thumbSize = max(1, listHeight * listHeight / max(rows.count, 1))
        let thumbStart = rows.count > listHeight
            ? (listHeight - thumbSize) * scrollTop / max(1, rows.count - listHeight) : 0

        for i in 0..<listHeight {
            let r = scrollTop + i
            var text = r < rows.count ? rowLine(rows[r], contentWidth, selected: rows[r].id == selectedID)
                                      : Line().render(width: contentWidth)
            if scrollable {
                let inThumb = i >= thumbStart && i < thumbStart + thumbSize
                text += Style.fg(inThumb ? Pal.dim : Pal.faint).sgr(baseBg: nil) + (inThumb ? "┃" : "│") + "\u{1b}[0m"
            }
            out.append(text)
        }
        return out
    }

    private func rowLine(_ row: Row, _ W: Int, selected: Bool) -> String {
        var line = Line(background: selected ? Pal.selBg : nil)
        line.add(selected ? "▌" : " ", .fg(Pal.accent, bold: true))

        switch row.kind {
        case .blank:
            return Line().render(width: W)

        case .group(let g):
            let isCollapsed = collapsed.contains(g.id) && search.isEmpty
            line.add(isCollapsed ? "▸ " : "▾ ", .fg(Pal.dim))
            line.add(g.title, .fg(255, bold: true))
            if let b = g.branch {
                line.add("  ⎇ ", .fg(g.isWorktree ? Pal.teal : Pal.blue))
                line.add(b, .fg(g.isWorktree ? Pal.teal : Pal.blue, bold: true))
            }
            if g.isWorktree { line.add("  worktree", .fg(Pal.faint + 3)) }
            var right = Line()
            if let b = busy[g.id] {
                right.add(String(Self.spinner[tick % Self.spinner.count]) + " " + b + " ", .fg(Pal.yellow))
            } else {
                let ports = g.tasks.reduce(0) { $0 + $1.ports.count }
                right.add("\(g.tasks.count) · \(ports) Ports ", .fg(Pal.dim))
            }
            if !g.isMisc {
                let room = W - line.width - right.width - 4
                if room > 12 {
                    line.add("  ")
                    line.add(Format.abbreviate(g.path).truncatedHead(room), .fg(Pal.dim))
                }
            }
            return compose(line, right, W, background: line.background)

        case .task(let t, _):
            return taskLine(t, line, W)

        case .child(let c, let t, _, let last):
            line.add("      " + (last ? "└ " : "├ "), .fg(Pal.faint + 4))
            let ports = c.uniquePorts
            var right = Line()
            if let b = busy["\(t.id)/\(c.key)"] {
                right.add(String(Self.spinner[tick % Self.spinner.count]) + " " + b + " ", .fg(Pal.yellow))
            }
            right.add("pid \(c.pid) ", .fg(Pal.faint + 5))
            var portLine = Line()
            for p in ports {
                portLine.add(" :\(p)", .fg(portColor(t.ports.first { $0.port == p }?.kind ?? .http), bold: true))
            }
            let labelRoom = W - line.width - right.width - portLine.width - 2
            line.add(Classifier.label(for: c).truncatedTail(max(8, labelRoom)), .fg(Pal.text))
            for seg in portLine.segments { line.add(seg.0, seg.1) }
            return compose(line, right, W, background: line.background)

        case .othersHeader(let n):
            line.add((othersExpanded || !search.isEmpty) ? "▾ " : "▸ ", .fg(Pal.dim))
            line.add("Weitere Listener", .fg(255, bold: true))
            line.add("  Apps & Hilfsprozesse mit offenen Ports · a klappt auf/zu", .fg(Pal.dim))
            var right = Line()
            right.add("\(n) ", .fg(Pal.dim))
            return compose(line, right, W, background: line.background)

        case .other(let o):
            line.add("   ○ ", .fg(Pal.dim))
            line.add(o.name, .fg(Pal.text, bold: true))
            if o.pids.count > 1 { line.add(" ×\(o.pids.count)", .fg(Pal.dim)) }
            line.add("  ")
            var right = Line()
            if let b = busy["o:" + o.id] {
                right.add(String(Self.spinner[tick % Self.spinner.count]) + " " + b + " ", .fg(Pal.yellow))
            }
            appendPorts(o.ports, to: &line, room: W - line.width - right.width - 1)
            return compose(line, right, W, background: line.background)
        }
    }

    private func taskLine(_ t: DevTask, _ base: Line, _ W: Int) -> String {
        var line = base
        let isBusy = busy[t.id]
        line.add("  ")
        if isBusy != nil {
            line.add(String(Self.spinner[tick % Self.spinner.count]), .fg(Pal.yellow, bold: true))
        } else {
            line.add("●", .fg(iconColor(t.tags, hasPorts: !t.ports.isEmpty)))
        }
        line.add(" ")
        if !t.children.isEmpty {
            line.add(expanded.contains(t.id) ? "▾ " : "▸ ", .fg(Pal.faint + 4))
        }

        // Responsive columns
        let cpuW = W >= 124 ? 7 : 0
        let memW = W >= 100 ? 8 : 0
        let upW = W >= 84 ? 10 : 0
        let launchW = W >= 112 ? 13 : 0
        let fixedRight = cpuW + memW + upW + launchW
        let portsNeeded = t.ports.reduce(0) { $0 + ":\($1.port)".count + 1 }
        let portsW = W >= 56 ? min(portsNeeded + 1, max(14, (W - fixedRight) * 2 / 5)) : 0
        let labelW = max(8, W - line.width - portsW - fixedRight - 1)

        line.add(t.label.padded(labelW), Style(fg: 255, bold: true))

        if portsW > 0 {
            var portLine = Line(background: line.background)
            appendPorts(t.ports, to: &portLine, room: portsW - 1)
            portLine.pad(to: portsW)
            for seg in portLine.segments { line.add(seg.0, seg.1) }
        }

        if let isBusy {
            line.add(" " + (isBusy + " …").padded(max(0, fixedRight - 1)), .fg(Pal.yellow, bold: true))
            return line.render(width: W)
        }
        if launchW > 0 {
            let (text, color) = launcherText(t.launcher)
            line.add((t.cwdMissing ? "Ordner weg!" : text).padded(launchW), .fg(t.cwdMissing ? Pal.red : color))
        }
        if upW > 0 { line.add(Format.uptimeShort(since: t.root.startTime).padded(upW - 1, right: true) + " ", .fg(Pal.dim)) }
        if memW > 0 { line.add(Format.bytes(t.residentBytes).padded(memW - 1, right: true) + " ", .fg(Pal.dim)) }
        if cpuW > 0 {
            let cpu = t.cpuPercent >= 0.5 ? Format.cpu(t.cpuPercent) : "–"
            line.add(cpu.padded(cpuW - 1, right: true) + " ", .fg(t.cpuPercent > 50 ? Pal.red : Pal.dim))
        }
        return line.render(width: W)
    }

    private func appendPorts(_ ports: [PortRef], to line: inout Line, room: Int) {
        var used = 0
        for (i, p) in ports.enumerated() {
            let token = ":\(p.port)"
            let remaining = ports.count - i
            let reserve = remaining > 1 ? 4 : 0
            if used + token.count + 1 + reserve > room && i > 0 {
                line.add("+\(remaining)", .fg(Pal.dim))
                return
            }
            line.add(token, .fg(portColor(p.kind), bold: true))
            line.add(" ")
            used += token.count + 1
        }
    }

    private func detailLines(_ W: Int, height: Int) -> [String] {
        guard let row = selectedRow else { return [] }
        var rowsOut: [(String, Line)] = []
        var title = ""

        func value(_ text: String, _ color: Int = Pal.text) -> Line {
            var l = Line()
            l.add(text, .fg(color))
            return l
        }

        switch row.kind {
        case .task(let t, _):
            title = t.label
            rowsOut.append(("Befehl", value(t.root.commandLine)))
            rowsOut.append(("Ordner", value(Format.abbreviate(t.cwd) + (t.cwdMissing ? "  (gelöscht!)" : ""), t.cwdMissing ? Pal.red : Pal.text)))
            var proc = "PID \(t.pid) · seit \(Format.uptime(since: t.root.startTime)) · \(Format.processes(t.processCount)) · \(Format.bytes(t.residentBytes))"
            if t.cpuPercent >= 0.5 { proc += " · CPU \(Format.cpu(t.cpuPercent))" }
            rowsOut.append(("Prozess", value(proc)))
            let (lt, lc) = launcherText(t.launcher)
            var start = Line()
            start.add(lt, .fg(lc, bold: true))
            if t.launcher == .orphan { start.add("  – Terminal ist weg, läuft unbemerkt im Hintergrund", .fg(Pal.dim)) }
            if let log = t.logPath { start.add("  Log: \(Format.abbreviate(log))  (l)", .fg(Pal.dim)) }
            if !t.tags.isEmpty { start.add("  · " + t.tags.joined(separator: ", "), .fg(Pal.dim)) }
            rowsOut.append(("Start", start))
            rowsOut.append(("Ports", portsDetail(t.ports)))
        case .child(let c, let t, _, _):
            title = Classifier.label(for: c)
            rowsOut.append(("Befehl", value(c.commandLine)))
            rowsOut.append(("Ordner", value(Format.abbreviate(c.cwd))))
            rowsOut.append(("Prozess", value("PID \(c.pid) · Teil von „\(t.label)“ · \(Format.bytes(c.residentBytes))")))
            rowsOut.append(("Ports", portsDetail(t.ports.filter { $0.pid == c.pid })))
        case .group(let g):
            title = g.title
            rowsOut.append(("Pfad", value(g.isMisc ? "–" : Format.abbreviate(g.path))))
            if let b = g.branch { rowsOut.append(("Branch", value(b + (g.isWorktree ? "  (Worktree)" : ""), g.isWorktree ? Pal.teal : Pal.blue))) }
            rowsOut.append(("Läuft", value(g.tasks.map(\.label).joined(separator: " · "))))
            rowsOut.append(("Ports", portsDetail(g.tasks.flatMap(\.ports))))
        case .other(let o):
            title = o.name
            rowsOut.append(("PIDs", value(o.pids.map(String.init).joined(separator: ", "))))
            rowsOut.append(("Ports", portsDetail(o.ports)))
            if let b = o.bundlePath { rowsOut.append(("App", value(Format.abbreviate(b)))) }
        case .othersHeader:
            title = "Weitere Listener"
            rowsOut.append(("Info", value("Apps und Hilfsprozesse mit offenen Ports, die keine Dev-Prozesse sind.", Pal.dim)))
        case .blank:
            break
        }

        var out: [String] = []
        var head = Line()
        head.add("── ", .fg(Pal.faint))
        head.add(title.truncatedTail(max(10, W - 8)), .fg(Pal.accent, bold: true))
        head.add(" ", .plain)
        head.add(String(repeating: "─", count: max(0, W - head.width)), .fg(Pal.faint))
        out.append(head.render(width: W))
        for (label, val) in rowsOut.prefix(height - 1) {
            var l = Line()
            l.add("  " + label.padded(9), .fg(Pal.dim))
            for seg in val.segments { l.add(seg.0, seg.1) }
            out.append(l.render(width: W))
        }
        while out.count < height { out.append(Line().render(width: W)) }
        return out
    }

    private func portsDetail(_ ports: [PortRef]) -> Line {
        var l = Line()
        if ports.isEmpty { l.add("keine", .fg(Pal.dim)); return l }
        for (i, p) in ports.enumerated() {
            if i < 9 { l.add("\(i + 1)", .fg(Pal.faint + 6)) }
            l.add(":\(p.port)", .fg(portColor(p.kind), bold: true))
            l.add(" \(p.ownerLabel.split(separator: " ").first ?? "")", .fg(Pal.dim))
            if p.scope == .any { l.add("ᴸᴬᴺ", .fg(Pal.faint + 6)) }
            l.add("   ")
        }
        return l
    }

    private func footerLines(_ W: Int) -> [String] {
        var sep = Line()
        sep.add(String(repeating: "─", count: W), .fg(Pal.faint))

        var line = Line()
        if let p = pending {
            line = Line(background: 52)
            line.add(" ⚠ ", Style(fg: 255, bg: 160, bold: true))
            line.add(" " + pendingText(p) + " ", .fg(255, bold: true))
            line.add("  y", .fg(Pal.yellow, bold: true))
            line.add(" = ja · jede andere Taste = nein", .fg(250))
        } else if let s = status {
            line.add(s.error ? " ✗ " : " ✓ ", .fg(s.error ? Pal.red : Pal.green, bold: true))
            line.add(s.text, .fg(s.error ? Pal.red : Pal.text))
        } else {
            line.add(" ")
            for (key, label) in hints() {
                let needed = key.count + label.count + 4
                if line.width + needed > W { break }
                line.add(" \(key) ", Style(fg: 255, bg: 238, bold: true))
                line.add(" \(label)  ", .fg(Pal.dim))
            }
        }
        return [sep.render(width: W), line.render(width: W - 1)]
    }

    private func hints() -> [(String, String)] {
        guard let row = selectedRow else { return [("/", "Suche"), ("?", "Hilfe"), ("q", "Ende")] }
        switch row.kind {
        case .group:
            return [("↑↓", "wählen"), ("⏎", "auf/zu"), ("e", "Editor"), ("t", "Terminal"), ("o", "Browser"),
                    ("x", "alle beenden"), ("/", "Suche"), ("?", "Hilfe"), ("q", "Ende")]
        case .task:
            return [("↑↓", "wählen"), ("o", "Browser"), ("e", "Editor"), ("r", "Neustart"), ("x", "beenden"),
                    ("⏎", "Details"), ("t", "Terminal"), ("1-9", "Port"), ("/", "Suche"), ("?", "Hilfe"), ("q", "Ende")]
        case .child:
            return [("↑↓", "wählen"), ("o", "Browser"), ("x", "nur diesen beenden"), ("←", "zurück"), ("?", "Hilfe"), ("q", "Ende")]
        case .other, .othersHeader:
            return [("↑↓", "wählen"), ("a", "auf/zu"), ("o", "Port öffnen"), ("x", "beenden"), ("?", "Hilfe"), ("q", "Ende")]
        case .blank:
            return []
        }
    }

    private func pendingText(_ p: Pending) -> String {
        switch p {
        case .kill(let t): return "„\(t.label)“ beenden? (\(Format.processes(t.processCount))\(t.ports.isEmpty ? "" : ", Ports " + t.ports.prefix(4).map { ":\($0.port)" }.joined(separator: " ")))"
        case .killChild(let c, _): return "PID \(c.pid) „\(Classifier.label(for: c))“ beenden?"
        case .killGroup(let g): return "Alle \(g.tasks.count) Prozessbäume in \(g.title)\(g.branch.map { " (\($0))" } ?? "") beenden?"
        case .killAll: return "ALLE \(snapshot.taskCount) Dev-Prozessbäume beenden?"
        case .killOther(let o): return "\(o.name) (\(o.pids.count) Prozess\(o.pids.count == 1 ? "" : "e")) beenden?"
        }
    }

    private func helpLines(_ W: Int, height: Int) -> [String] {
        let entries: [(String, String)] = [
            ("↑ ↓  j k", "auswählen  (Maus: klicken & scrollen)"),
            ("⏎  Leertaste", "Gruppe auf-/zuklappen, Unterprozesse zeigen"),
            ("← →", "zuklappen / aufklappen"),
            ("Tab", "zur nächsten Projektgruppe springen"),
            ("o", "ersten Port im Browser öffnen (DBs: Adresse kopieren)"),
            ("1 … 9", "n-ten Port öffnen"),
            ("e", "Worktree im Editor öffnen (code .)"),
            ("t / f", "Worktree im Terminal / Finder öffnen"),
            ("r", "neu starten (im Hintergrund, Log-Datei)"),
            ("R", "im Terminal neu starten (Live-Ausgabe)"),
            ("x", "beenden (ganzer Prozessbaum, mit Bestätigung)"),
            ("X", "alle Dev-Prozesse beenden"),
            ("l", "Log ansehen (bei von Portier gestarteten Prozessen)"),
            ("c / p", "Befehl / Pfad kopieren"),
            ("H", "diesen Befehl dauerhaft ausblenden"),
            ("a", "weitere Listener (Apps) auf-/zuklappen"),
            ("/", "suchen: Projekt, Branch, Port, Befehl"),
            ("Ctrl-R", "sofort neu scannen"),
            ("q", "beenden"),
        ]
        var out: [String] = [Line().render(width: W)]
        var title = Line()
        title.add("   Tastenkürzel", .fg(Pal.accent, bold: true))
        title.add("   (beliebige Taste schließt)", .fg(Pal.dim))
        out.append(title.render(width: W))
        out.append(Line().render(width: W))
        for (key, desc) in entries {
            var l = Line()
            l.add("   ")
            l.add(" " + key.padded(14) + " ", Style(fg: 255, bg: 238, bold: true))
            l.add("  " + desc, .fg(Pal.text))
            out.append(l.render(width: W))
        }
        while out.count < height { out.append(Line().render(width: W)) }
        return Array(out.prefix(height))
    }

    // MARK: Helpers

    private func compose(_ left: Line, _ right: Line, _ W: Int, background: Int? = nil) -> String {
        var line = Line(background: background)
        let rightWidth = right.width
        let leftRoom = max(0, W - rightWidth)
        // truncate the left part if needed, keeping one column of air before the right part
        let leftMax = left.width > leftRoom ? max(0, leftRoom - 1) : leftRoom
        var used = 0
        for (text, style) in left.segments {
            guard used < leftMax else { break }
            var t = text
            if used + t.count > leftMax { t = t.truncatedTail(leftMax - used) }
            line.add(t, style)
            used += t.count
        }
        line.pad(to: leftRoom)
        for seg in right.segments { line.add(seg.0, seg.1) }
        return line.render(width: W)
    }

    private func portColor(_ kind: PortKind) -> Int {
        switch kind {
        case .http: return Pal.blue
        case .service: return Pal.purple
        case .debug: return Pal.orange
        }
    }

    private func launcherText(_ l: Launcher) -> (String, Int) {
        switch l {
        case .orphan: return ("⚠ verwaist", Pal.warn)
        case .agent(let n), .agentTool(let n): return ("✦ " + n, Pal.pink)
        case .terminal(let n): return (n, Pal.dim)
        case .editorTerminal(let n), .editor(let n): return (n, Pal.blue)
        case .app(let n): return (n, Pal.dim)
        case .portier: return ("◆ Portier", Pal.green)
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
            case "SSH-Tunnel": return 105
            default: continue
            }
        }
        return hasPorts ? 250 : 243
    }
}
