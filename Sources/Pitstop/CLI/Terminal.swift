import Darwin
import Foundation

// MARK: - Raw terminal

/// Saved so we can always restore the terminal, even from atexit / signal paths.
nonisolated(unsafe) private var savedTermios: termios?

private func restoreTerminalAtExit() {
    guard var t = savedTermios else { return }
    let reset = "\u{1b}[?1000l\u{1b}[?1006l\u{1b}[?2026l\u{1b}[0m\u{1b}[?25h\u{1b}[?1049l"
    _ = reset.withCString { Darwin.write(STDOUT_FILENO, $0, strlen($0)) }
    tcsetattr(STDIN_FILENO, TCSAFLUSH, &t)
    savedTermios = nil
}

final class Terminal {
    private(set) var width = 80
    private(set) var height = 24

    func enter() {
        var original = termios()
        tcgetattr(STDIN_FILENO, &original)
        savedTermios = original
        atexit { restoreTerminalAtExit() }

        var raw = original
        raw.c_iflag &= ~tcflag_t(BRKINT | ICRNL | INPCK | ISTRIP | IXON)
        raw.c_oflag &= ~tcflag_t(OPOST)
        raw.c_cflag |= tcflag_t(CS8)
        raw.c_lflag &= ~tcflag_t(ECHO | ICANON | IEXTEN | ISIG)
        withUnsafeMutablePointer(to: &raw.c_cc) { ptr in
            ptr.withMemoryRebound(to: cc_t.self, capacity: Int(NCCS)) { cc in
                cc[Int(VMIN)] = 0
                cc[Int(VTIME)] = 0
            }
        }
        tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw)
        // alt screen, hide cursor, SGR mouse
        write("\u{1b}[?1049h\u{1b}[?25l\u{1b}[?1000h\u{1b}[?1006h\u{1b}[2J")
        updateSize()
    }

    func leave() { restoreTerminalAtExit() }

    func updateSize() {
        var ws = winsize()
        let ok = withUnsafeMutablePointer(to: &ws) { ioctl(STDOUT_FILENO, TIOCGWINSZ, $0) }
        if ok == 0, ws.ws_col > 0, ws.ws_row > 0 {
            width = Int(ws.ws_col)
            height = Int(ws.ws_row)
        }
    }

    func write(_ s: String) {
        let bytes = Array(s.utf8)
        bytes.withUnsafeBufferPointer { buf in
            var offset = 0
            while offset < buf.count {
                let n = Darwin.write(STDOUT_FILENO, buf.baseAddress! + offset, buf.count - offset)
                if n < 0 { if errno == EINTR || errno == EAGAIN { continue } else { return } }
                offset += n
            }
        }
    }
}

// MARK: - Keys

enum Key: Equatable {
    case up, down, left, right, pageUp, pageDown, home, end
    case enter, escape, backspace, tab, backtab, delete
    case char(Character)
    case ctrl(Character)
    case mouse(button: Int, x: Int, y: Int, press: Bool)
}

enum KeyParser {
    static func parse(_ b: [UInt8]) -> [Key] {
        var keys: [Key] = []
        var i = 0
        while i < b.count {
            let c = b[i]
            switch c {
            case 0x1b:
                if i + 1 >= b.count { keys.append(.escape); i += 1; continue }
                let n = b[i + 1]
                if n == UInt8(ascii: "[") {
                    var j = i + 2
                    while j < b.count && !(0x40...0x7e).contains(b[j]) { j += 1 }
                    guard j < b.count else { i = b.count; continue }
                    let params = String(decoding: b[(i + 2)..<j], as: UTF8.self)
                    let final = Character(UnicodeScalar(b[j]))
                    keys.append(csi(params: params, final: final))
                    i = j + 1
                } else if n == UInt8(ascii: "O"), i + 2 < b.count {
                    switch b[i + 2] {
                    case UInt8(ascii: "A"): keys.append(.up)
                    case UInt8(ascii: "B"): keys.append(.down)
                    case UInt8(ascii: "C"): keys.append(.right)
                    case UInt8(ascii: "D"): keys.append(.left)
                    case UInt8(ascii: "H"): keys.append(.home)
                    case UInt8(ascii: "F"): keys.append(.end)
                    default: break
                    }
                    i += 3
                } else {
                    keys.append(.escape) // Alt+key → treat as escape
                    i += 2
                }
            case 13, 10: keys.append(.enter); i += 1
            case 127, 8: keys.append(.backspace); i += 1
            case 9: keys.append(.tab); i += 1
            case 1...26: keys.append(.ctrl(Character(UnicodeScalar(c + 96)))); i += 1
            default:
                // UTF-8 sequence
                var len = 1
                if c >= 0xf0 { len = 4 } else if c >= 0xe0 { len = 3 } else if c >= 0xc0 { len = 2 }
                let end = min(i + len, b.count)
                if let ch = String(bytes: b[i..<end], encoding: .utf8)?.first { keys.append(.char(ch)) }
                i = end
            }
        }
        return keys
    }

    private static func csi(params: String, final: Character) -> Key {
        if params.hasPrefix("<"), final == "M" || final == "m" {
            let parts = params.dropFirst().split(separator: ";").compactMap { Int($0) }
            if parts.count == 3 { return .mouse(button: parts[0], x: parts[1], y: parts[2], press: final == "M") }
        }
        switch (params, final) {
        case (_, "A"): return .up
        case (_, "B"): return .down
        case (_, "C"): return .right
        case (_, "D"): return .left
        case (_, "H"), ("1", "~"), ("7", "~"): return .home
        case (_, "F"), ("4", "~"), ("8", "~"): return .end
        case ("5", "~"): return .pageUp
        case ("6", "~"): return .pageDown
        case ("3", "~"): return .delete
        case (_, "Z"): return .backtab     // Shift-Tab
        default: return .escape
        }
    }
}

// MARK: - Styled line builder

/// 256-color palette used by the TUI.
enum Pal {
    static let accent = 209, accentBg = 202, blue = 75, purple = 177, orange = 215, warn = 214
    static let green = 114, red = 203, pink = 211, teal = 80, yellow = 222, dim = 245, faint = 239
    static let selBg = 236, text = 252, border = 239, muted = 242, modalBg = 235
}

struct Style: Equatable {
    var fg: Int?
    var bg: Int?
    var bold = false
    var dim = false
    var italic = false
    var reverse = false

    static let plain = Style()
    static func fg(_ c: Int, bold: Bool = false) -> Style { Style(fg: c, bold: bold) }

    func sgr(baseBg: Int?) -> String {
        var codes = ["0"]
        if bold { codes.append("1") }
        if dim { codes.append("2") }
        if italic { codes.append("3") }
        if reverse { codes.append("7") }
        if let fg { codes.append("38;5;\(fg)") }
        if let b = bg ?? baseBg { codes.append("48;5;\(b)") }
        return "\u{1b}[" + codes.joined(separator: ";") + "m"
    }
}

struct Line {
    private(set) var segments: [(String, Style)] = []
    var background: Int?

    init(background: Int? = nil) { self.background = background }

    var width: Int { segments.reduce(0) { $0 + $1.0.count } }

    mutating func add(_ text: String, _ style: Style = .plain) {
        guard !text.isEmpty else { return }
        segments.append((text, style))
    }

    mutating func pad(to column: Int) {
        let w = width
        if w < column { add(String(repeating: " ", count: column - w)) }
    }

    /// Renders exactly `width` columns, truncating with "…".
    func render(width total: Int) -> String {
        var out = ""
        var used = 0
        for (text, style) in segments {
            guard used < total else { break }
            var t = text
            if used + t.count > total {
                let room = total - used
                t = room > 1 ? String(t.prefix(room - 1)) + "…" : String(t.prefix(room))
            }
            out += style.sgr(baseBg: background) + t
            used += t.count
        }
        if used < total {
            out += Style.plain.sgr(baseBg: background) + String(repeating: " ", count: total - used)
        }
        return out + "\u{1b}[0m"
    }
}

extension String {
    func truncatedHead(_ max: Int) -> String {
        guard count > max, max > 1 else { return self }
        return "…" + suffix(max - 1)
    }

    func truncatedTail(_ max: Int) -> String {
        guard count > max, max > 1 else { return self }
        return prefix(max - 1) + "…"
    }

    func padded(_ n: Int, right: Bool = false) -> String {
        let t = truncatedTail(n)
        let pad = String(repeating: " ", count: max(0, n - t.count))
        return right ? pad + t : t + pad
    }
}

// MARK: - Screen buffer

struct Rect {
    var x: Int, y: Int, w: Int, h: Int
    func contains(_ px: Int, _ py: Int) -> Bool { px >= x && px < x + w && py >= y && py < y + h }
}

/// A full-screen cell buffer: panels, boxes and overlays are drawn into it, then flushed in one write.
struct Canvas {
    struct Cell: Equatable {
        var ch: Character = " "
        var style = Style.plain
    }

    let width: Int
    let height: Int
    private var cells: [Cell]

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        cells = Array(repeating: Cell(), count: width * height)
    }

    /// Writes one character; a style without background keeps the cell's current background.
    mutating func put(_ x: Int, _ y: Int, _ ch: Character, _ style: Style = .plain) {
        guard x >= 0, y >= 0, x < width, y < height else { return }
        var st = style
        if st.bg == nil { st.bg = cells[y * width + x].style.bg }
        cells[y * width + x] = Cell(ch: ch, style: st)
    }

    /// Draws text clipped to `limit` columns (ending in … when cut). Returns the column after it.
    @discardableResult
    mutating func text(_ x: Int, _ y: Int, _ s: String, _ style: Style = .plain, max limit: Int? = nil) -> Int {
        let room = min(limit ?? (width - x), width - x)
        guard room > 0, !s.isEmpty else { return x }
        var chars = Array(s)
        if chars.count > room { chars = Array(chars.prefix(room - 1)) + ["…"] }
        for (i, c) in chars.enumerated() { put(x + i, y, c, style) }
        return x + chars.count
    }

    @discardableResult
    mutating func line(_ x: Int, _ y: Int, _ l: Line, max limit: Int) -> Int {
        var cx = x
        for (t, st) in l.segments {
            let room = x + limit - cx
            guard room > 0 else { break }
            cx = text(cx, y, t, st, max: room)
        }
        return cx
    }

    /// Right-aligns `l` so that it ends just before column `right`.
    mutating func lineRight(_ right: Int, _ y: Int, _ l: Line) {
        line(right - l.width, y, l, max: l.width)
    }

    mutating func fill(_ r: Rect, bg: Int?) {
        for y in max(0, r.y)..<min(height, r.y + r.h) {
            for x in max(0, r.x)..<min(width, r.x + r.w) {
                cells[y * width + x] = Cell(ch: " ", style: Style(bg: bg))
            }
        }
    }

    /// Rounded box with an optional title on the left and a caption on the right of the top border.
    mutating func box(_ r: Rect, color: Int, title: Line? = nil, caption: Line? = nil) {
        guard r.w >= 4, r.h >= 2 else { return }
        let st = Style.fg(color)
        let right = r.x + r.w - 1, bottom = r.y + r.h - 1
        for x in r.x...right {
            put(x, r.y, "─", st)
            put(x, bottom, "─", st)
        }
        for y in r.y...bottom {
            put(r.x, y, "│", st)
            put(right, y, "│", st)
        }
        put(r.x, r.y, "╭", st); put(right, r.y, "╮", st)
        put(r.x, bottom, "╰", st); put(right, bottom, "╯", st)

        var captionStart = right - 1
        if let caption, caption.width > 0, r.w > caption.width + 12 {
            captionStart = right - 2 - caption.width   // "… ─ caption ─╮"
            put(captionStart - 1, r.y, " ")
            line(captionStart, r.y, caption, max: caption.width)
            put(right - 2, r.y, " ")
        }
        if let title, title.width > 0 {
            let room = captionStart - (r.x + 3) - 2
            guard room > 2 else { return }
            put(r.x + 2, r.y, " ")
            let end = line(r.x + 3, r.y, title, max: room)
            put(end, r.y, " ")
        }
    }

    /// Fades everything (used behind dialogs).
    mutating func dim() {
        for i in cells.indices { cells[i].style = Style(fg: 238) }
    }

    func render() -> String {
        var out = "\u{1b}[?2026h"
        for y in 0..<height {
            out += "\u{1b}[\(y + 1);1H"
            var last: Style?
            for x in 0..<width {
                let cell = cells[y * width + x]
                if cell.style != last {
                    out += cell.style.sgr(baseBg: nil)
                    last = cell.style
                }
                out.append(cell.ch)
            }
            out += "\u{1b}[0m"
        }
        return out + "\u{1b}[?2026l"
    }
}
