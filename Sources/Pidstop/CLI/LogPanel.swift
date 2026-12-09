import Darwin
import Foundation

/// The TUI's output dialog: follows a process's log file live (like `tail -f`), keeps ANSI colors,
/// scrolls back. For processes that write straight into a terminal it explains why there's nothing to show.
struct LogPanel {
    enum Action { case none, close, openExternal, restart(inTerminal: Bool) }

    typealias Cells = [(Character, Style)]

    let task: DevTask
    let name: String
    let path: String?
    let target: LibProc.OutputTarget

    private var lines: [Cells] = []
    private var fileSize: off_t = -1
    private var modified: timespec = timespec()
    private var wrapped: [Cells] = []
    private var wrappedWidth = 0
    /// Display rows scrolled up from the bottom; 0 = follow live.
    private var offset = 0
    private var pageHeight = 10

    init(task: DevTask, process: ProcInfo? = nil) {
        self.task = task
        let pid = process?.pid ?? task.pid
        name = process.map { Classifier.label(for: $0) } ?? task.label
        let target = LibProc.output(pid)
        self.target = target
        if case .file(let p) = target {
            path = p
        } else {
            path = process == nil ? task.logPath : nil
        }
        _ = refresh()
    }

    // MARK: Reading

    /// Re-reads the tail of the file when it changed. Returns true if there is something new to draw.
    mutating func refresh() -> Bool {
        guard let path else { return false }
        var st = stat()
        guard stat(path, &st) == 0 else { return false }
        if st.st_size == fileSize, st.st_mtimespec.tv_sec == modified.tv_sec, st.st_mtimespec.tv_nsec == modified.tv_nsec { return false }
        let previousCount = lines.count
        let grew = st.st_size >= fileSize
        fileSize = st.st_size
        modified = st.st_mtimespec
        lines = Self.readTail(path).map { Ansi.parse($0) }
        wrappedWidth = 0
        // keep the view where it is while scrolled back
        if offset > 0, grew { offset += max(0, lines.count - previousCount) }
        return true
    }

    private static func readTail(_ path: String, maxBytes: UInt64 = 384 * 1024, maxLines: Int = 4000) -> [String] {
        guard let fh = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? fh.close() }
        let size = (try? fh.seekToEnd()) ?? 0
        let start = size > maxBytes ? size - maxBytes : 0
        try? fh.seek(toOffset: start)
        let data = (try? fh.readToEnd()) ?? Data()
        var text = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
        if start > 0, let nl = text.firstIndex(of: "\n") { text = String(text[text.index(after: nl)...]) }
        var result = text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            // progress bars redraw with \r — show what ended up on screen
            guard line.contains("\r") else { return String(line) }
            return String(line.split(separator: "\r", omittingEmptySubsequences: true).last ?? "")
        }
        if result.last == "" { result.removeLast() }
        return Array(result.suffix(maxLines))
    }

    // MARK: Keys

    mutating func handle(_ key: Key) -> Action {
        switch key {
        case .escape, .char("q"), .char("l"), .enter: return .close
        case .up, .char("k"): scroll(1)
        case .down, .char("j"): scroll(-1)
        case .pageUp, .ctrl("u"), .char("b"): scroll(max(1, pageHeight - 2))
        case .pageDown, .ctrl("d"), .char(" "): scroll(-max(1, pageHeight - 2))
        case .home, .char("g"): offset = Int.max / 2; scroll(0)
        case .end, .char("G"), .char("f"): offset = 0
        case .char("o"): return path == nil ? .none : .openExternal
        case .char("r"): return path == nil ? .restart(inTerminal: false) : .none
        case .char("R"): return .restart(inTerminal: true)
        case .mouse(64, _, _, _): scroll(3)
        case .mouse(65, _, _, _): scroll(-3)
        default: break
        }
        return .none
    }

    private mutating func scroll(_ delta: Int) {
        offset = max(0, min(max(0, wrapped.count - pageHeight), offset + delta))
    }

    // MARK: Drawing

    mutating func draw(_ c: inout Canvas) {
        if path == nil { drawExplanation(&c); return }

        let r = Rect(x: 2, y: 1, w: max(20, c.width - 4), h: max(6, c.height - 2))
        c.fill(r, bg: Pal.modalBg)
        var title = Line()
        title.add("Ausgabe", .fg(Pal.accent, bold: true))
        title.add("  " + name, .fg(255, bold: true))
        var caption = Line()
        caption.add(Format.abbreviate(path ?? "").truncatedHead(max(10, r.w / 2 - 6)), .fg(Pal.muted))
        c.box(r, color: Pal.border + 3, title: title, caption: caption)

        let inner = Rect(x: r.x + 2, y: r.y + 1, w: r.w - 4, h: r.h - 2)
        pageHeight = inner.h
        if wrappedWidth != inner.w {
            wrapped = lines.flatMap { Self.wrap($0, width: inner.w) }
            wrappedWidth = inner.w
        }
        offset = min(offset, max(0, wrapped.count - inner.h))

        if wrapped.isEmpty {
            c.text(inner.x, inner.y, "Noch keine Ausgabe – neue Zeilen erscheinen hier live.", .fg(Pal.muted))
        } else {
            let end = wrapped.count - offset
            let start = max(0, end - inner.h)
            for (i, row) in wrapped[start..<end].enumerated() {
                for (x, cell) in row.enumerated() { c.put(inner.x + x, inner.y + i, cell.0, cell.1) }
            }
            // scrollbar on the right border
            if wrapped.count > inner.h {
                let thumb = max(1, inner.h * inner.h / wrapped.count)
                let top = (inner.h - thumb) * start / max(1, wrapped.count - inner.h)
                for y in 0..<thumb { c.put(r.x + r.w - 1, inner.y + top + y, "┃", .fg(Pal.accent)) }
            }
        }

        // bottom border: keys left, live state right
        var keys = Line()
        keys.add(" ")
        for (key, label) in [("esc", "schließen"), ("↑↓", "scrollen"), ("G", "live"), ("o", "im Terminal")] {
            keys.add(key, .fg(Pal.accent, bold: true))
            keys.add(" " + label + "  ", .fg(Pal.muted))
        }
        c.line(r.x + 2, r.y + r.h - 1, keys, max: r.w - 4)
        var state = Line()
        if offset == 0 {
            state.add(" ● ", .fg(Pal.green, bold: true))
            state.add("live ", .fg(Pal.green))
        } else {
            state.add(" ⏸ ", .fg(Pal.yellow, bold: true))
            state.add("\(offset) Zeilen zurück · G springt ans Ende ", .fg(Pal.yellow))
        }
        if r.w > keys.width + state.width + 6 { c.lineRight(r.x + r.w - 2, r.y + r.h - 1, state) }
    }

    /// No readable file: say where the output goes and offer a restart that captures it.
    private func drawExplanation(_ c: inout Canvas) {
        var text: [(String, Style)] = []
        switch target {
        case .terminal(let tty):
            let where_ = Format.launcher(task.launcher)
            text = [
                ("„\(name)“ schreibt direkt in ein Terminal (\(where_) · \(tty.replacingOccurrences(of: "/dev/", with: ""))).", .fg(255, bold: true)),
                ("Diese Ausgabe gibt macOS nur an das Terminal-Fenster weiter –", .fg(Pal.text)),
                ("mitlesen kann Pidstop sie nicht, ohne den Prozess neu zu starten.", .fg(Pal.text)),
            ]
        default:
            text = [
                ("„\(name)“ schreibt seine Ausgabe nirgendwohin, wo Pidstop sie lesen kann.", .fg(255, bold: true)),
                ("stdout geht nach /dev/null, in eine Pipe oder einen Socket. Manche Dienste", .fg(Pal.text)),
                ("(z. B. Datenbanken) schreiben stattdessen in ein eigenes Logfile.", .fg(Pal.text)),
            ]
        }
        let w = min(c.width - 4, 84), h = 12
        let r = Rect(x: (c.width - w) / 2, y: max(1, (c.height - h) / 2), w: w, h: h)
        c.fill(r, bg: Pal.modalBg)
        var title = Line()
        title.add("Ausgabe", .fg(Pal.accent, bold: true))
        title.add("  " + name, .fg(255, bold: true))
        c.box(r, color: Pal.border + 3, title: title)
        for (i, (t, st)) in text.enumerated() { c.text(r.x + 3, r.y + 2 + i, t, st, max: r.w - 6) }

        let options: [(String, String)] = [
            ("r", "im Hintergrund neu starten – ab dann erscheint die Ausgabe hier"),
            ("R", "in einem neuen Terminal-Fenster neu starten"),
            ("esc", "schließen"),
        ]
        for (i, (key, label)) in options.enumerated() {
            c.text(r.x + 3, r.y + 6 + i, key, .fg(Pal.accent, bold: true))
            c.text(r.x + 9, r.y + 6 + i, label, .fg(Pal.text), max: r.w - 12)
        }
    }

    private static func wrap(_ cells: Cells, width: Int) -> [Cells] {
        guard width > 0, cells.count > width else { return [cells] }
        return stride(from: 0, to: cells.count, by: width).map { Array(cells[$0..<min(cells.count, $0 + width)]) }
    }
}

// MARK: - ANSI → styled cells

enum Ansi {
    /// Keeps SGR colors/bold, drops cursor movement, OSC links and other control sequences.
    static func parse(_ s: String) -> LogPanel.Cells {
        let base = Style.fg(Pal.text)
        var out: LogPanel.Cells = []
        var style = base
        let chars = Array(s)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch == "\u{1b}" {
                guard i + 1 < chars.count else { break }
                switch chars[i + 1] {
                case "[":
                    var j = i + 2
                    var params = ""
                    while j < chars.count, let a = chars[j].asciiValue, !(0x40...0x7e).contains(a) {
                        params.append(chars[j])
                        j += 1
                    }
                    if j < chars.count, chars[j] == "m" { style = sgr(params, style, base) }
                    i = j + 1
                case "]":
                    var j = i + 2                      // OSC (e.g. hyperlinks) until BEL or ESC \
                    while j < chars.count, chars[j] != "\u{07}", chars[j] != "\u{1b}" { j += 1 }
                    if j < chars.count, chars[j] == "\u{1b}" { j += 1 }
                    i = j + 1
                default:
                    i += 2
                }
                continue
            }
            if ch == "\t" {
                for _ in 0..<(4 - out.count % 4) { out.append((" ", style)) }
            } else if let a = ch.asciiValue, a < 0x20 || a == 0x7f {
                // other control characters: skip
            } else {
                out.append((ch, style))
            }
            i += 1
        }
        return out
    }

    private static func sgr(_ params: String, _ current: Style, _ base: Style) -> Style {
        var st = current
        let codes = params.isEmpty ? [0] : params.split(separator: ";", omittingEmptySubsequences: false).map { Int($0) ?? 0 }
        var k = 0
        func extended(_ k: inout Int) -> Int? {
            if k + 2 < codes.count, codes[k + 1] == 5 { k += 2; return codes[k] }
            if k + 4 < codes.count, codes[k + 1] == 2 {
                let (r, g, b) = (codes[k + 2], codes[k + 3], codes[k + 4])
                k += 4
                func q(_ v: Int) -> Int { max(0, min(5, (v * 6) / 256)) }
                return 16 + 36 * q(r) + 6 * q(g) + q(b)
            }
            return nil
        }
        while k < codes.count {
            let code = codes[k]
            switch code {
            case 0: st = base
            case 1: st.bold = true
            case 2: st.dim = true
            case 3: st.italic = true
            case 7: st.reverse = true
            case 22: st.bold = false; st.dim = false
            case 23: st.italic = false
            case 27: st.reverse = false
            case 30...37: st.fg = code == 30 ? 8 : code - 30      // black text would vanish on the dark dialog
            case 90...97: st.fg = code - 90 + 8
            case 39: st.fg = base.fg
            case 40...47: st.bg = code - 40
            case 100...107: st.bg = code - 100 + 8
            case 49: st.bg = nil
            case 38: if let c = extended(&k) { st.fg = c }
            case 48: if let c = extended(&k) { st.bg = c }
            default: break
            }
            k += 1
        }
        return st
    }
}
