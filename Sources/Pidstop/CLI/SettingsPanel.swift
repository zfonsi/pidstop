import Foundation

/// The TUI's settings dialog. Same UserDefaults as the menu bar app, so changes apply to both.
struct SettingsPanel {
    enum Item: Equatable {
        case editor, terminal, sort, others, agentTools
        case hidden(String)
    }

    enum Action {
        case none, close
        /// Something changed: show `message`, rebuild and rescan.
        case changed(String)
    }

    private(set) var items: [Item] = []
    private var selected = 0
    private var hiddenScroll = 0
    private var hiddenRows = 1

    private static let general: [Item] = [.editor, .terminal, .sort, .others, .agentTools]

    init() { reload() }

    private mutating func reload() {
        items = Self.general + Settings.hiddenCommands.map { .hidden($0) }
        selected = max(0, min(selected, items.count - 1))
    }

    // MARK: Keys

    mutating func handle(_ key: Key) -> Action {
        switch key {
        case .escape, .char("q"), .char(","): return .close
        case .up, .char("k"): move(-1)
        case .down, .char("j"): move(1)
        case .home, .char("g"): selected = 0
        case .end, .char("G"): selected = items.count - 1
        case .left, .char("h"): return adjust(-1)
        case .right, .char("l"): return adjust(1)
        case .enter, .char(" "): return activate()
        case .delete, .backspace, .char("x"):
            if case .hidden = items[selected] { return activate() }
        case .mouse(64, _, _, _): move(-1)
        case .mouse(65, _, _, _): move(1)
        default: break
        }
        return .none
    }

    private mutating func move(_ delta: Int) {
        selected = max(0, min(items.count - 1, selected + delta))
    }

    /// ← → cycle choices and flip switches; never un-hides by accident.
    private mutating func adjust(_ dir: Int) -> Action {
        switch items[selected] {
        case .editor:
            return cycle(AppCatalog.installedEditors, current: Settings.editorBundleID, dir: dir, label: "Editor") { Settings.editorBundleID = $0 }
        case .terminal:
            return cycle(AppCatalog.installedTerminals, current: Settings.terminalBundleID, dir: dir, label: "Terminal") { Settings.terminalBundleID = $0 }
        case .sort:
            Settings.groupSort = dir > 0 ? Settings.groupSort.next : Settings.groupSort.previous
            return .changed("Sort order: \(Settings.groupSort.title)")
        case .others:
            Settings.showOtherListeners.toggle()
            return .changed("Other listeners " + (Settings.showOtherListeners ? "shown" : "hidden"))
        case .agentTools:
            Settings.showAgentTools.toggle()
            return .changed("Helper processes " + (Settings.showAgentTools ? "shown" : "hidden"))
        case .hidden:
            return .none
        }
    }

    private mutating func activate() -> Action {
        guard case .hidden(let command) = items[selected] else { return adjust(1) }
        Settings.hiddenCommands.removeAll { $0 == command }
        reload()
        return .changed("“\(Self.short(command, 40))” unhidden")
    }

    private func cycle(_ apps: [AppCatalog.Entry], current: String, dir: Int, label: String, set: (String) -> Void) -> Action {
        guard !apps.isEmpty else { return .none }
        let i = apps.firstIndex { $0.bundleID == current } ?? (dir > 0 ? -1 : 0)
        let next = apps[((i + dir) % apps.count + apps.count) % apps.count]
        set(next.bundleID)
        return .changed("\(label): \(next.name)")
    }

    // MARK: Drawing

    func height(maxHeight: Int) -> Int {
        let hidden = max(1, Settings.hiddenCommands.count)
        // border, padding, heading, settings, hotkey note, gap, heading, commands, padding, border
        return min(maxHeight, 1 + 1 + 1 + Self.general.count + 1 + 1 + 1 + hidden + 1 + 1)
    }

    mutating func draw(_ c: inout Canvas) {
        let w = min(c.width - 4, 96)
        let h = height(maxHeight: c.height - 2)
        let r = Rect(x: (c.width - w) / 2, y: max(1, (c.height - h) / 2), w: w, h: h)
        c.fill(r, bg: Pal.modalBg)
        var title = Line()
        title.add("Settings", .fg(Pal.accent, bold: true))
        var caption = Line()
        caption.add("shared with the menu bar app", .fg(Pal.muted))
        c.box(r, color: Pal.border + 3, title: title, caption: caption)

        var keys = Line()
        keys.add(" ")
        for (key, label) in [("esc", "close"), ("↑↓", "select"), ("← →", "change"), ("⏎", "toggle / unhide")] {
            keys.add(key, .fg(Pal.accent, bold: true))
            keys.add(" " + label + "  ", .fg(Pal.muted))
        }
        c.line(r.x + 2, r.y + r.h - 1, keys, max: r.w - 4)

        let x0 = r.x + 3, iw = r.w - 6, bottom = r.y + r.h - 1
        let valueX = x0 + 20, descX = x0 + 49
        var y = r.y + 2

        c.text(x0, y, "GENERAL", .fg(Pal.muted, bold: true))
        y += 1
        for (i, item) in Self.general.enumerated() where y < bottom {
            let isSelected = i == selected
            row(&c, x0: x0, y: y, width: iw, selected: isSelected)
            let (label, value, valueStyle, desc) = describe(item)
            c.text(x0 + 2, y, label, .fg(isSelected ? 255 : Pal.text, bold: isSelected))
            var v = Line()
            if case .others = item {} else if case .agentTools = item {} else { v.add("‹ ", .fg(isSelected ? Pal.accent : Pal.faint)) }
            v.add(value, valueStyle)
            if case .others = item {} else if case .agentTools = item {} else { v.add(" ›", .fg(isSelected ? Pal.accent : Pal.faint)) }
            c.line(valueX, y, v, max: descX - valueX - 1)
            if iw > 70 { c.text(descX, y, desc, .fg(Pal.muted), max: x0 + iw - descX) }
            y += 1
        }
        if y < bottom {
            var note = Line()
            note.add("Hotkey", .fg(Pal.muted))
            note.add(Settings.hotkey.map { " \($0.display)" } ?? " off", .fg(Pal.text))
            note.add(" and “Launch at login” are set in the menu bar app.", .fg(Pal.muted))
            c.line(x0 + 2, y, note, max: iw - 2)
            y += 2
        }

        let hidden = Settings.hiddenCommands
        guard y < bottom else { return }
        c.text(x0, y, hidden.isEmpty ? "HIDDEN COMMANDS" : "HIDDEN COMMANDS (\(hidden.count))", .fg(Pal.muted, bold: true))
        y += 1
        hiddenRows = max(1, bottom - y)
        let firstY = y
        guard !hidden.isEmpty else {
            if y < bottom { c.text(x0 + 2, y, "Nothing hidden – press H in the list to hide the selected command.", .fg(Pal.muted), max: iw - 2) }
            return
        }
        // keep the selected command visible
        let selHidden = selected - Self.general.count
        var scroll = hiddenScroll
        if selHidden >= 0 {
            if selHidden < scroll { scroll = selHidden }
            if selHidden >= scroll + hiddenRows { scroll = selHidden - hiddenRows + 1 }
        }
        scroll = max(0, min(scroll, max(0, hidden.count - hiddenRows)))
        hiddenScroll = scroll
        for (j, command) in hidden.enumerated().dropFirst(scroll) where y < bottom {
            let isSelected = j == selHidden
            row(&c, x0: x0, y: y, width: iw, selected: isSelected)
            let hint = isSelected ? "⏎ unhide" : ""
            c.text(x0 + 2, y, Self.short(command, iw - 4 - hint.count - 2), .fg(isSelected ? 255 : Pal.dim))
            if isSelected { c.text(x0 + iw - hint.count, y, hint, .fg(Pal.accent, bold: true)) }
            y += 1
        }
        if scroll > 0 { c.put(r.x + r.w - 1, firstY, "▲", .fg(Pal.muted)) }
        if scroll + hiddenRows < hidden.count { c.put(r.x + r.w - 1, bottom - 1, "▼", .fg(Pal.muted)) }
    }

    private func row(_ c: inout Canvas, x0: Int, y: Int, width: Int, selected: Bool) {
        guard selected else { return }
        c.fill(Rect(x: x0, y: y, w: width, h: 1), bg: Pal.selBg)
        c.put(x0, y, "▌", .fg(Pal.accent))
    }

    private func describe(_ item: Item) -> (String, String, Style, String) {
        func onOff(_ on: Bool) -> (String, Style) { on ? ("● on", .fg(Pal.green, bold: true)) : ("○ off", .fg(Pal.muted)) }
        switch item {
        case .editor:
            return ("Editor", AppCatalog.name(for: Settings.editorBundleID), .fg(255, bold: true), "for e and code .")
        case .terminal:
            let runsScripts = AppCatalog.entry(for: Settings.terminalBundleID)?.runsScripts ?? true
            return ("Terminal", AppCatalog.name(for: Settings.terminalBundleID), .fg(255, bold: true),
                    runsScripts ? "for t, R and logs" : "for t (R and logs use Terminal)")
        case .sort:
            return ("Sort order", Settings.groupSort.title, .fg(255, bold: true), "same as s in the list")
        case .others:
            let (v, st) = onOff(Settings.showOtherListeners)
            return ("Other listeners", v, st, "apps with open ports")
        case .agentTools:
            let (v, st) = onOff(Settings.showAgentTools)
            return ("Helper processes", v, st, "MCP servers & editor tools without a port")
        case .hidden(let cmd):
            return (cmd, "", .plain, "")
        }
    }

    static func short(_ command: String, _ max: Int) -> String {
        let home = NSHomeDirectory()
        let s = command.replacingOccurrences(of: home, with: "~")
        return s.truncatedTail(Swift.max(8, max))
    }
}
