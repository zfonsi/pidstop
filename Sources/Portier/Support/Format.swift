import Foundation

enum Format {
    static func abbreviate(_ path: String) -> String {
        let home = Classifier.home
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }

    static func uptime(since date: Date, now: Date = Date()) -> String {
        let s = max(0, Int(now.timeIntervalSince(date)))
        if s < 60 { return "gerade gestartet" }
        let m = s / 60, h = m / 60, d = h / 24
        if d > 0 { return h % 24 > 0 ? "\(d) T \(h % 24) h" : "\(d) T" }
        if h > 0 { return m % 60 > 0 ? "\(h) h \(m % 60) min" : "\(h) h" }
        return "\(m) min"
    }

    /// Compact variant for table columns: "3T 4h", "1h 12m", "5m".
    static func uptimeShort(since date: Date, now: Date = Date()) -> String {
        let s = max(0, Int(now.timeIntervalSince(date)))
        if s < 60 { return "\(s)s" }
        let m = s / 60, h = m / 60, d = h / 24
        if d > 0 { return h % 24 > 0 ? "\(d)T \(h % 24)h" : "\(d)T" }
        if h > 0 { return m % 60 > 0 ? "\(h)h \(m % 60)m" : "\(h)h" }
        return "\(m)m"
    }

    static func processes(_ n: Int) -> String { n == 1 ? "1 Prozess" : "\(n) Prozesse" }

    static func bytes(_ b: UInt64) -> String {
        let mb = Double(b) / 1_048_576
        if mb >= 1024 { return String(format: "%.1f GB", mb / 1024).replacingOccurrences(of: ".", with: ",") }
        return "\(Int(mb.rounded())) MB"
    }

    static func cpu(_ pct: Double) -> String {
        if pct < 0.5 { return "0 %" }
        if pct < 10 { return String(format: "%.1f %%", pct).replacingOccurrences(of: ".", with: ",") }
        return "\(Int(pct.rounded())) %"
    }

    static func launcher(_ l: Launcher) -> String {
        switch l {
        case .terminal(let n): return n
        case .editorTerminal(let n): return "\(n) Terminal"
        case .agent(let n): return n
        case .agentTool(let n): return n
        case .editor(let n): return n
        case .app(let n): return n
        case .portier: return "Portier"
        case .orphan: return "verwaist"
        case .gitHook: return "git hook"
        }
    }

    static func relative(_ date: Date) -> String {
        let s = Int(Date().timeIntervalSince(date))
        if s < 5 { return "gerade eben" }
        if s < 60 { return "vor \(s) s" }
        return "vor \(s / 60) min"
    }
}
