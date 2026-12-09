import AppKit
import Combine
import ServiceManagement
import SwiftUI

struct Toast: Identifiable, Equatable {
    let id = UUID()
    let text: String
    let isError: Bool
}

/// State + actions for the menu bar popover.
@MainActor
final class AppStore: ObservableObject {
    @Published private(set) var snapshot: Snapshot = .empty
    @Published private(set) var isScanning = false
    @Published var busy: [String: String] = [:]
    @Published var toast: Toast?
    @Published var search = ""
    @Published var showingSettings = false
    @Published var expanded: Set<String> = []
    @Published var othersExpanded = false
    @Published var collapsedGroups: Set<String> = Settings.collapsedGroups {
        didSet { Settings.collapsedGroups = collapsedGroups }
    }

    // Settings mirrors
    @Published var editorBundleID = Settings.editorBundleID { didSet { Settings.editorBundleID = editorBundleID } }
    @Published var terminalBundleID = Settings.terminalBundleID { didSet { Settings.terminalBundleID = terminalBundleID } }
    @Published var showOtherListeners = Settings.showOtherListeners { didSet { Settings.showOtherListeners = showOtherListeners } }
    @Published var showAgentTools = Settings.showAgentTools {
        didSet { Settings.showAgentTools = showAgentTools; refresh() }
    }
    @Published var hiddenCommands = Settings.hiddenCommands {
        didSet { Settings.hiddenCommands = hiddenCommands; refresh() }
    }
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled
    @Published var groupSort = Settings.groupSort { didSet { Settings.groupSort = groupSort } }
    @Published var hotkey = Settings.hotkey {
        didSet { Settings.hotkey = hotkey; applyHotkey() }
    }
    /// False if another app already grabbed the combination.
    @Published private(set) var hotkeyAvailable = true
    /// Bumped when the popover opens via hotkey, so the search field takes focus.
    @Published var focusSearchTick = 0
    @Published var blurSearchTick = 0
    /// Keyboard selection in the popover ("g:<group>" / "t:<task>"), see KeyboardNavigation.swift.
    @Published var selection: String?
    @Published var killRequest: KillRequest? { didSet { killChoice = 0 } }
    /// 0 = "Kill", 1 = "Cancel"
    @Published var killChoice = 0

    func applyHotkey() {
        hotkeyAvailable = GlobalHotKey.shared.register(hotkey)
    }

    var closePopover: (() -> Void)?
    var isVisible = false { didSet { schedule() } }

    private let scanner = ProcessScanner()
    private let scanQueue = DispatchQueue(label: "pidstop.scan", qos: .userInitiated)
    private let actionQueue = DispatchQueue(label: "pidstop.actions", qos: .userInitiated, attributes: .concurrent)
    private var timer: Timer?
    private var toastTask: DispatchWorkItem?

    func start() {
        refresh()
        schedule()
    }

    private func schedule() {
        timer?.invalidate()
        let interval: TimeInterval = isVisible ? 2.5 : 20
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        timer?.tolerance = interval * 0.2
    }

    func refresh() {
        syncFromSettings()
        guard !isScanning else { return }
        isScanning = true
        let options = Settings.scanOptions()
        let scanner = self.scanner
        scanQueue.async {
            ProcessActions.reapChildren()
            let snap = scanner.scan(options: options)
            DispatchQueue.main.async {
                self.snapshot = snap
                self.isScanning = false
            }
        }
    }

    /// `pid` writes the same settings (hidden commands, sort, editor …) — pick up its changes.
    func syncFromSettings() {
        if editorBundleID != Settings.editorBundleID { editorBundleID = Settings.editorBundleID }
        if terminalBundleID != Settings.terminalBundleID { terminalBundleID = Settings.terminalBundleID }
        if showOtherListeners != Settings.showOtherListeners { showOtherListeners = Settings.showOtherListeners }
        if showAgentTools != Settings.showAgentTools { showAgentTools = Settings.showAgentTools }
        if hiddenCommands != Settings.hiddenCommands { hiddenCommands = Settings.hiddenCommands }
        if groupSort != Settings.groupSort { groupSort = Settings.groupSort }
    }

    // MARK: Derived

    var visibleGroups: [ProjectGroup] { snapshot.groups(matching: search).sorted(by: groupSort) }

    var visibleOthers: [OtherListener] {
        showOtherListeners ? snapshot.others(matching: search) : []
    }

    // MARK: Toasts

    func show(_ text: String, error: Bool = false) {
        toast = Toast(text: text, isError: error)
        toastTask?.cancel()
        let item = DispatchWorkItem { [weak self] in
            withAnimation(.easeOut(duration: 0.2)) { self?.toast = nil }
        }
        toastTask = item
        DispatchQueue.main.asyncAfter(deadline: .now() + (error ? 5 : 2.5), execute: item)
    }

    // MARK: Process actions

    private func perform(id: String, status: String, success: String?, refreshLater: Bool = false,
                         _ work: @escaping @Sendable () throws -> Void) {
        busy[id] = status
        actionQueue.async {
            var failure: String?
            do { try work() } catch { failure = error.localizedDescription }
            DispatchQueue.main.async {
                self.busy[id] = nil
                if let failure { self.show(failure, error: true) } else if let success { self.show(success) }
                self.refresh()
                if refreshLater {
                    for delay in [1.5, 4.0] {
                        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { self.refresh() }
                    }
                }
            }
        }
    }

    func kill(_ task: DevTask) {
        let root = task.pid, members = task.memberPids
        perform(id: task.id, status: "Killing…", success: "Killed “\(task.label)”") {
            let left = ProcessActions.terminate(root: root, knownMembers: members)
            if !left.isEmpty { throw ActionError.stillRunning(left) }
        }
    }

    func kill(child: ProcInfo, in task: DevTask) {
        let pid = child.pid
        perform(id: "\(task.id)/\(child.key)", status: "Killing…", success: "Killed PID \(pid)") {
            let left = ProcessActions.terminate(root: pid)
            if !left.isEmpty { throw ActionError.stillRunning(left) }
        }
    }

    func restart(_ task: DevTask) {
        perform(id: task.id, status: "Restarting…", success: "Restarted “\(task.label)”", refreshLater: true) {
            _ = try ProcessActions.restartInBackground(task)
        }
    }

    func restartInTerminal(_ task: DevTask) {
        let terminal = terminalBundleID
        perform(id: task.id, status: "Restarting…", success: nil, refreshLater: true) {
            try ProcessActions.restartInTerminal(task, terminalBundleID: terminal)
        }
    }

    func kill(group: ProjectGroup) {
        let trees = group.tasks.map { ($0.pid, $0.memberPids) }
        let n = trees.count
        perform(id: group.id, status: "Killing all…", success: "Killed \(n) process \(n == 1 ? "tree" : "trees") in \(group.title)") {
            try Self.killTrees(trees)
        }
    }

    func killAllTasks() {
        let trees = snapshot.tasks.map { ($0.pid, $0.memberPids) }
        let count = trees.count
        perform(id: "__all__", status: "Killing all…", success: "Killed \(count) process \(count == 1 ? "tree" : "trees")") {
            try Self.killTrees(trees)
        }
    }

    func kill(other: OtherListener) {
        let pids = other.pids
        perform(id: "other/\(other.id)", status: "Killing…", success: "Killed \(other.name)") {
            let left = ProcessActions.terminate(pids: pids)
            if !left.isEmpty { throw ActionError.stillRunning(left) }
        }
    }

    nonisolated private static func killTrees(_ trees: [(pid_t, [pid_t])]) throws {
        let group = DispatchGroup()
        let lock = NSLock()
        var left: [pid_t] = []
        for (root, members) in trees {
            DispatchQueue.global(qos: .userInitiated).async(group: group) {
                let l = ProcessActions.terminate(root: root, knownMembers: members)
                lock.lock(); left += l; lock.unlock()
            }
        }
        group.wait()
        if !left.isEmpty { throw ActionError.stillRunning(left) }
    }

    func hide(_ task: DevTask) {
        hiddenCommands.append(task.root.commandLine)
        show("“\(task.label)” hidden – unhide it in Settings")
    }

    // MARK: Opening

    func openEditor(_ path: String) {
        do { try ProcessActions.openInEditor(path, bundleID: editorBundleID); closePopover?() } catch { show(error.localizedDescription, error: true) }
    }

    func openTerminal(_ path: String) {
        do { try ProcessActions.openInTerminal(path, bundleID: terminalBundleID); closePopover?() } catch { show(error.localizedDescription, error: true) }
    }

    func reveal(_ path: String) {
        ProcessActions.revealInFinder(path)
        closePopover?()
    }

    func openLog(_ path: String) {
        do { try ProcessActions.tailLog(path, terminalBundleID: terminalBundleID); closePopover?() } catch { show(error.localizedDescription, error: true) }
    }

    func activate(_ port: PortRef) {
        if port.kind.opensInBrowser {
            ProcessActions.openInBrowser(port: port.port)
            closePopover?()
        } else {
            ProcessActions.copy("localhost:\(port.port)")
            show("localhost:\(port.port) copied")
        }
    }

    func copy(_ text: String, label: String) {
        ProcessActions.copy(text)
        show("\(label) copied")
    }

    // MARK: Settings

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            show("Login item: \(error.localizedDescription)", error: true)
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func toggleGroup(_ id: String) {
        if collapsedGroups.contains(id) { collapsedGroups.remove(id) } else { collapsedGroups.insert(id) }
    }

    var allGroupsCollapsed: Bool {
        let ids = snapshot.groups.map(\.id)
        return !ids.isEmpty && ids.allSatisfy(collapsedGroups.contains)
    }

    func toggleAllGroups() {
        if allGroupsCollapsed { collapsedGroups = [] } else { collapsedGroups.formUnion(snapshot.groups.map(\.id)) }
    }

    func toggleExpanded(_ id: String) {
        if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) }
    }
}
