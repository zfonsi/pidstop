import AppKit
import SwiftUI

/// A kill that waits for confirmation in the popover (← → choose, ⏎ confirm, esc cancel).
struct KillRequest: Identifiable {
    let id = UUID()
    let title: String
    let detail: String
    let perform: () -> Void
}

/// Keyboard control of the popover — the same keys as in the TUI.
/// Selection ids: "g:<group id>" for project headers, "t:<task id>" for processes.
extension AppStore {
    private enum NavKey: Equatable {
        case up, down, left, right, enter, space, escape, tab, backtab, delete
        case char(Character)
    }

    private static func navKey(_ e: NSEvent) -> NavKey? {
        switch e.keyCode {
        case 126: return .up
        case 125: return .down
        case 123: return .left
        case 124: return .right
        case 36, 76: return .enter
        case 53: return .escape
        case 48: return e.modifierFlags.contains(.shift) ? .backtab : .tab
        case 51, 117: return .delete
        case 49: return .space
        default: return e.characters?.first.map { .char($0) }
        }
    }

    /// Returns true when the key was handled and must not reach the search field.
    func handleKey(_ event: NSEvent, searchFocused: Bool) -> Bool {
        guard !showingSettings else { return false }
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              let key = Self.navKey(event) else { return false }

        if killRequest != nil {
            handleConfirm(key)
            return true
        }

        if searchFocused {
            switch key {
            case .down, .tab:
                leaveSearch()
                if selection == nil { selectFirst() } else { moveSelection(1) }
            case .enter:
                leaveSearch()
                if selection == nil { selectFirst() }
            case .escape:
                if search.isEmpty { closePopover?() } else { search = "" }
            default:
                return false
            }
            return true
        }

        switch key {
        case .up, .char("k"): moveSelection(-1)
        case .down, .char("j"): moveSelection(1)
        case .tab: jumpToGroup(1)
        case .backtab: jumpToGroup(-1)
        case .left: collapseSelection()
        case .right: expandSelection()
        case .enter, .space: toggleSelection()
        case .escape:
            closePopover?()
        case .delete, .char("x"): askKillSelection()
        case .char("X"):
            let count = snapshot.taskCount
            guard count > 0 else { break }
            let projects = snapshot.groups.count
            killRequest = KillRequest(title: count == 1 ? "Kill 1 dev process?" : "Kill all \(count) dev processes?",
                                      detail: projects == 1 ? "in 1 project" : "in \(projects) projects") { [weak self] in
                self?.killAllTasks()
            }
        case .char(","):
            showingSettings = true
        case .char("/"):
            focusSearchTick += 1
        case .char("q"):
            closePopover?()
        case .char("z"):
            withAnimationIfVisible { toggleAllGroups() }
            if case .task(_, let g)? = resolvedSelection { selection = "g:" + g.id }
        case .char("s"):
            groupSort = groupSort.next
            show("Sort: \(groupSort.title)")
        case .char(let c):
            performShortcut(c)
        }
        return true
    }

    // MARK: Selection

    private enum Resolved {
        case group(ProjectGroup)
        case task(DevTask, ProjectGroup)
    }

    private func isCollapsed(_ g: ProjectGroup) -> Bool { collapsedGroups.contains(g.id) && search.isEmpty }

    /// Everything the arrow keys can land on, top to bottom.
    var navigationIDs: [String] {
        visibleGroups.flatMap { g in ["g:" + g.id] + (isCollapsed(g) ? [] : g.tasks.map { "t:" + $0.id }) }
    }

    private var resolvedSelection: Resolved? {
        guard let selection else { return nil }
        for g in visibleGroups {
            if selection == "g:" + g.id { return .group(g) }
            if let t = g.tasks.first(where: { "t:" + $0.id == selection }) { return .task(t, g) }
        }
        return nil
    }

    private func selectFirst() {
        selection = navigationIDs.first
    }

    private func moveSelection(_ delta: Int) {
        let ids = navigationIDs
        guard !ids.isEmpty else { return }
        guard let current = selection, let i = ids.firstIndex(of: current) else {
            if delta > 0 { selection = ids.first } else { focusSearchTick += 1 }
            return
        }
        let next = i + delta
        if next < 0 {
            // ↑ above the first row goes back into the search field
            selection = nil
            focusSearchTick += 1
        } else {
            selection = ids[min(ids.count - 1, next)]
        }
    }

    /// Tab / Shift-Tab: next / previous project header, wrapping around.
    private func jumpToGroup(_ dir: Int) {
        let ids = navigationIDs.filter { $0.hasPrefix("g:") }
        guard !ids.isEmpty else { return }
        let currentGroup: String? = {
            switch resolvedSelection {
            case .group(let g)?: return "g:" + g.id
            case .task(_, let g)?: return "g:" + g.id
            case nil: return nil
            }
        }()
        guard let i = currentGroup.flatMap({ ids.firstIndex(of: $0) }) else {
            selection = dir > 0 ? ids.first : ids.last
            return
        }
        // from a process, Shift-Tab first goes to its own project header
        if dir < 0, case .task? = resolvedSelection { selection = ids[i]; return }
        selection = ids[((i + dir) % ids.count + ids.count) % ids.count]
    }

    private func collapseSelection() {
        switch resolvedSelection {
        case .group(let g)?:
            if !collapsedGroups.contains(g.id) { withAnimationIfVisible { toggleGroup(g.id) } }
        case .task(let t, let g)?:
            if expanded.contains(t.id) { withAnimationIfVisible { toggleExpanded(t.id) } } else { selection = "g:" + g.id }
        case nil: break
        }
    }

    private func expandSelection() {
        switch resolvedSelection {
        case .group(let g)?:
            if collapsedGroups.contains(g.id) { withAnimationIfVisible { toggleGroup(g.id) } }
            else if let first = g.tasks.first { selection = "t:" + first.id }
        case .task(let t, _)?:
            if !t.children.isEmpty, !expanded.contains(t.id) { withAnimationIfVisible { toggleExpanded(t.id) } }
        case nil: selectFirst()
        }
    }

    private func toggleSelection() {
        switch resolvedSelection {
        case .group(let g)?: withAnimationIfVisible { toggleGroup(g.id) }
        case .task(let t, _)?:
            if t.children.isEmpty { openFirstPort(of: t) } else { withAnimationIfVisible { toggleExpanded(t.id) } }
        case nil: selectFirst()
        }
    }

    // MARK: Actions

    private func performShortcut(_ c: Character) {
        let selected = resolvedSelection
        let task: DevTask? = { if case .task(let t, _)? = selected { return t } else { return nil } }()
        let group: ProjectGroup? = {
            switch selected {
            case .group(let g)?: return g
            case .task(_, let g)?: return g
            case nil: return nil
            }
        }()
        let path = task?.cwd ?? (group?.isMisc == false ? group?.path : nil)

        switch c {
        case "o":
            if let t = task ?? group?.tasks.first(where: { !$0.ports.isEmpty }) { openFirstPort(of: t) }
        case "1"..."9":
            let n = Int(String(c))! - 1
            if let t = task, t.ports.indices.contains(n) { activate(t.ports[n]) }
        case "e": if let path { openEditor(path) }
        case "t": if let path { openTerminal(path) }
        case "f": if let path { reveal(path) }
        case "r", "R":
            guard let t = task else { show("Restart only works for single processes", error: true); return }
            if c == "r" { restart(t) } else { restartInTerminal(t) }
        case "l":
            guard let t = task else { return }
            if let log = t.logPath { openLog(log) }
            else { show("“\(t.label)” writes straight to a terminal – its output is only visible there", error: true) }
        case "c": if let t = task { copy(t.root.commandLine, label: "Command") }
        case "p": if let path { copy(path, label: "Path") }
        default: break
        }
    }

    private func openFirstPort(of t: DevTask) {
        if let port = t.ports.first(where: { $0.kind.opensInBrowser }) ?? t.ports.first { activate(port) }
    }

    private func askKillSelection() {
        switch resolvedSelection {
        case .task(let t, _)?:
            let ports = t.ports.prefix(4).map { ":\($0.port)" }.joined(separator: " ")
            killRequest = KillRequest(title: "Kill “\(t.label)”?",
                                      detail: Format.processes(t.processCount) + (ports.isEmpty ? "" : " · " + ports)) { [weak self] in
                self?.kill(t)
            }
        case .group(let g)?:
            killRequest = KillRequest(title: "Kill everything in \(g.title)\(g.branch.map { " · \($0)" } ?? "")?",
                                      detail: g.tasks.count == 1 ? "1 entry" : "\(g.tasks.count) entries") { [weak self] in
                self?.kill(group: g)
            }
        case nil: break
        }
    }

    private func handleConfirm(_ key: NavKey) {
        switch key {
        case .left, .right, .tab, .char("h"), .char("l"): killChoice = 1 - killChoice
        case .enter, .space: killChoice == 0 ? confirmKill() : cancelKill()
        case .char("y"): confirmKill()
        case .escape, .char("n"), .char("q"): cancelKill()
        default: break
        }
    }

    func confirmKill() {
        let request = killRequest
        killRequest = nil
        request?.perform()
    }

    func cancelKill() {
        killRequest = nil
    }

    private func leaveSearch() {
        blurSearchTick += 1
    }

    private func withAnimationIfVisible(_ body: () -> Void) {
        withAnimation(.spring(duration: 0.25), body)
    }
}
