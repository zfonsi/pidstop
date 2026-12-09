import AppKit
import SwiftUI

struct PopoverView: View {
    @EnvironmentObject var store: AppStore

    var body: some View {
        ZStack {
            if store.showingSettings {
                SettingsPane().transition(.move(edge: .trailing).combined(with: .opacity))
            } else {
                MainPane().transition(.move(edge: .leading).combined(with: .opacity))
            }
        }
        .frame(width: 580)
        .animation(.spring(duration: 0.28), value: store.showingSettings)
    }
}

// MARK: - Main pane

struct MainPane: View {
    @EnvironmentObject var store: AppStore
    @State private var contentHeight: CGFloat = 200
    @FocusState private var searchFocused: Bool

    private let maxListHeight: CGFloat = 620

    var body: some View {
        VStack(spacing: 0) {
            header
            searchField
            if let request = store.killRequest {
                KillConfirmBar(request: request)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            if let toast = store.toast {
                ToastView(toast: toast)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            Divider().opacity(0.6)
            ScrollViewReader { proxy in
                ScrollView {
                    list
                        .padding(12)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                }
                .onChange(of: store.selection) { _, id in
                    guard let id else { return }
                    withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id) }
                }
            }
            .frame(height: min(max(contentHeight, 120), maxListHeight))
            Divider().opacity(0.6)
            footer
        }
        .animation(.easeOut(duration: 0.2), value: store.toast)
        .animation(.easeOut(duration: 0.18), value: store.killRequest?.id)
        .onChange(of: store.blurSearchTick) { searchFocused = false }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(LinearGradient(colors: [Color(red: 1, green: 0.63, blue: 0.27), Color(red: 0.91, green: 0.2, blue: 0.18)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                Image(systemName: "stopwatch")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.white)
            }
            .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 0) {
                Text("Pidstop").font(.system(size: 14, weight: .bold))
                summary.font(.system(size: 10.5)).monospacedDigit()
            }
            Spacer()
            if store.snapshot.groups.count > 1 {
                SortMenu()
                IconButton(systemName: store.allGroupsCollapsed ? "rectangle.expand.vertical" : "rectangle.compress.vertical",
                           help: store.allGroupsCollapsed ? "Expand all projects" : "Collapse all projects") {
                    withAnimation(.spring(duration: 0.3)) { store.toggleAllGroups() }
                }
            }
            IconButton(systemName: "arrow.clockwise", help: "Refresh (⌘R)") { store.refresh() }
                .rotationEffect(.degrees(store.isScanning ? 180 : 0))
                .animation(.easeInOut(duration: 0.35), value: store.isScanning)
                .keyboardShortcut("r", modifiers: .command)
            IconButton(systemName: "gearshape", help: "Settings (⌘,)") { store.showingSettings = true }
                .keyboardShortcut(",", modifiers: .command)
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    private var summary: some View {
        let s = store.snapshot
        let orphans = s.tasks.filter { $0.launcher == .orphan }.count
        let ports = s.portCount == 1 ? "port" : "ports"
        return HStack(spacing: 0) {
            Text("\(s.taskCount) running · \(s.portCount) \(ports)").foregroundStyle(.secondary)
            if orphans > 0 { Text(" · \(orphans) orphaned").foregroundStyle(.orange) }
        }
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            TextField("Project, branch, port, command…", text: $store.search)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($searchFocused)
                .onExitCommand { store.search = "" }
                .onChange(of: store.focusSearchTick) { searchFocused = true }
            if !store.search.isEmpty {
                Button { store.search = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.06)))
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
    }

    // MARK: List

    @ViewBuilder
    private var list: some View {
        let groups = store.visibleGroups
        let others = store.visibleOthers
        VStack(alignment: .leading, spacing: 10) {
            if groups.isEmpty && others.isEmpty {
                EmptyState(searching: !store.search.isEmpty, hasData: store.snapshot.scannedAt != .distantPast)
            }
            ForEach(groups) { group in
                GroupCard(group: group)
            }
            if !others.isEmpty {
                OthersCard(others: others)
            }
            if store.snapshot.hiddenCount > 0 && store.search.isEmpty {
                let hidden = store.snapshot.hiddenCount
                let noun = hidden == 1 ? "helper process" : "helper processes"
                Text("\(hidden) \(noun) (MCP servers, editor tools, git hooks) hidden")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 2)
            }
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 8) {
            if let busy = store.busy["__all__"] {
                ProgressView().controlSize(.small)
                Text(busy).font(.system(size: 11)).foregroundStyle(.secondary)
            } else if store.selection != nil {
                KeyHints(items: [("↑↓", "select"), ("o", "open"), ("e", "editor"), ("r", "restart"),
                                 ("x", "kill"), ("esc", "close")])
            } else {
                if let hotkey = store.hotkey {
                    Text("\(hotkey.display) opens Pidstop · ↓ for keyboard control")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer()
            if store.snapshot.taskCount > 0 {
                ConfirmButton(systemName: "stop.circle", help: "Kill all dev processes",
                              title: "Kill All", confirmTitle: "Kill all \(store.snapshot.taskCount)?") {
                    store.killAllTasks()
                }
            }
            IconButton(systemName: "power", help: "Quit Pidstop (⌘Q)", hoverTint: .red) { NSApp.terminate(nil) }
                .keyboardShortcut("q", modifiers: .command)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

/// Inline confirmation for keyboard kills: ← → choose, ⏎ confirm, esc cancel — or click.
struct KillConfirmBar: View {
    @EnvironmentObject var store: AppStore
    let request: KillRequest

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "stop.circle.fill")
                .font(.system(size: 18))
                .foregroundStyle(.red)
            VStack(alignment: .leading, spacing: 2) {
                Text(request.title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                Text(request.detail).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
                Text("← → select · ⏎ confirm · y kill now · esc cancel")
                    .font(.system(size: 9.5)).foregroundStyle(.tertiary)
            }
            Spacer(minLength: 8)
            choice("Kill", index: 0) { store.confirmKill() }
            choice("Cancel", index: 1) { store.cancelKill() }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.red.opacity(0.09)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.red.opacity(0.35)))
    }

    private func choice(_ title: String, index: Int, action: @escaping () -> Void) -> some View {
        let active = store.killChoice == index
        return Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(active ? Color.white : Color.primary)
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(active ? (index == 0 ? Color.red : Color.gray) : Color.primary.opacity(0.08)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// "↑↓ select  ⏎ expand/collapse …" in the footer while navigating with the keyboard.
struct KeyHints: View {
    let items: [(String, String)]

    var body: some View {
        HStack(spacing: 9) {
            ForEach(items, id: \.0) { key, label in
                HStack(spacing: 3) {
                    Text(key).font(.system(size: 10, weight: .bold, design: .rounded)).foregroundStyle(.secondary)
                    Text(label).font(.system(size: 10)).foregroundStyle(.tertiary)
                }
                .fixedSize()
            }
        }
        .lineLimit(1)
    }
}

/// Header button: choose how projects are ordered (shared with the TUI).
struct SortMenu: View {
    @EnvironmentObject var store: AppStore
    @State private var hovering = false

    var body: some View {
        Menu {
            Picker("Sort Projects", selection: $store.groupSort) {
                ForEach(GroupSort.allCases, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Image(systemName: "arrow.up.arrow.down")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(store.groupSort == .nameAscending ? (hovering ? Color.primary : .secondary) : Color.accentColor)
                .frame(width: 26, height: 24)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(hovering ? 0.1 : 0)))
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Sort: \(store.groupSort.title)")
        .onHover { hovering = $0 }
    }
}

// MARK: - Group card

struct GroupCard: View {
    @EnvironmentObject var store: AppStore
    let group: ProjectGroup
    @State private var hovering = false

    private var collapsed: Bool { store.collapsedGroups.contains(group.id) && store.search.isEmpty }
    private var selected: Bool { store.selection == "g:" + group.id }

    var body: some View {
        SectionCard {
            header
                .background(selected ? Color.accentColor.opacity(0.16) : .clear)
                .overlay(alignment: .leading) {
                    if selected { Capsule().fill(Color.accentColor).frame(width: 3).padding(.vertical, 6) }
                }
                .id("g:" + group.id)
            if !collapsed {
                ForEach(Array(group.tasks.enumerated()), id: \.element.id) { index, task in
                    if index > 0 { Divider().padding(.leading, 66).opacity(0.4) }
                    TaskRow(task: task, indent: 18)
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(collapsed ? 0 : 90))
                    .frame(width: 10)
                Image(systemName: group.isMisc ? "tray.fill" : (group.isWorktree ? "arrow.triangle.branch" : "folder.fill"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(group.isWorktree ? Color.teal : Color.accentColor)
                    .frame(width: 26, height: 26)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill((group.isWorktree ? Color.teal : Color.accentColor).opacity(0.14)))

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(group.title).font(.system(size: 13, weight: .bold)).lineLimit(1)
                        if let branch = group.branch {
                            Pill(text: branch, systemName: "arrow.triangle.branch", tint: group.isWorktree ? .teal : .accentColor)
                                .layoutPriority(-1)
                        }
                        if collapsed {
                            Text("\(group.tasks.count)").font(.system(size: 10, weight: .bold)).foregroundStyle(.secondary)
                                .padding(.horizontal, 5).background(Capsule().fill(Color.primary.opacity(0.08)))
                                .help(group.tasks.count == 1 ? "1 entry collapsed" : "\(group.tasks.count) entries collapsed")
                        }
                    }
                    if !group.isMisc {
                        Text(Format.abbreviate(group.path))
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.head)
                            .help(group.path)
                    }
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { withAnimation(.spring(duration: 0.25)) { store.toggleGroup(group.id) } }
            .help(collapsed ? "Expand" : "Collapse")

            Spacer(minLength: 4)

            if let busy = store.busy[group.id] {
                ProgressView().controlSize(.small)
                Text(busy).font(.system(size: 10.5)).foregroundStyle(.secondary)
            } else {
                HStack(spacing: 0) {
                    if !group.isMisc {
                        AppIconButton(bundleID: store.terminalBundleID,
                                      help: "Open in \(AppCatalog.name(for: store.terminalBundleID))") {
                            store.openTerminal(group.path)
                        }
                        IconButton(systemName: "folder", help: "Show in Finder") { store.reveal(group.path) }
                    }
                    if group.tasks.count > 1 {
                        ConfirmButton(systemName: "stop.circle", help: "Kill all \(group.tasks.count) process trees here") {
                            store.kill(group: group)
                        }
                    }
                }
                .opacity(hovering || selected ? 1 : 0)
                .allowsHitTesting(hovering || selected)
                if !group.isMisc {
                    AppIconButton(bundleID: store.editorBundleID,
                                  help: "Open in \(AppCatalog.name(for: store.editorBundleID)) (code .)") {
                        store.openEditor(group.path)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .contextMenu {
            if !group.isMisc {
                Button("Copy Path") { store.copy(group.path, label: "Path") }
                if let b = group.branch { Button("Copy Branch") { store.copy(b, label: "Branch") } }
            }
            Button(collapsed ? "Expand" : "Collapse") { store.toggleGroup(group.id) }
        }
    }
}

// MARK: - Task row

struct TaskRow: View {
    @EnvironmentObject var store: AppStore
    let task: DevTask
    /// Lines the row up under its group's icon (the group header has a chevron in front).
    var indent: CGFloat = 0
    @State private var hovering = false
    @State private var showAllPorts = false

    private static let portLimit = 4
    private var visiblePorts: [PortRef] {
        showAllPorts || task.ports.count <= Self.portLimit + 1 ? task.ports : Array(task.ports.prefix(Self.portLimit))
    }
    private var hiddenPorts: Int { task.ports.count - visiblePorts.count }

    private var expanded: Bool { store.expanded.contains(task.id) }
    private var busy: String? { store.busy[task.id] }
    private var selected: Bool { store.selection == "t:" + task.id }
    private var showActions: Bool { hovering || selected }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 10) {
                TaskIcon(tags: task.tags, hasPorts: !task.ports.isEmpty, orphan: task.launcher == .orphan)
                    .opacity(busy == nil ? 1 : 0.4)

                VStack(alignment: .leading, spacing: 4) {
                    FlowLayout(spacing: 5, lineSpacing: 4, leadingMaxWidth: task.ports.isEmpty ? nil : 200) {
                        titleLine
                        ForEach(visiblePorts) { port in
                            PortChip(port: port) { store.activate(port) }
                        }
                        if hiddenPorts > 0 {
                            Button { withAnimation(.spring(duration: 0.25)) { showAllPorts = true } } label: {
                                Text("+\(hiddenPorts)")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2.5)
                                    .background(Capsule().fill(Color.primary.opacity(0.07)))
                            }
                            .buttonStyle(.plain)
                            .help(task.ports.dropFirst(visiblePorts.count).map { ":\($0.port)" }.joined(separator: " "))
                        }
                    }
                    metaLine
                }

                Spacer(minLength: 8)
                trailing
            }
            if expanded && !task.children.isEmpty {
                ChildList(task: task)
                    .padding(.leading, 36)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(.leading, 12 + indent)
        .padding(.trailing, 12)
        .padding(.vertical, 8)
        .background(selected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(hovering ? 0.045 : 0))
        .overlay(alignment: .leading) {
            if selected { Capsule().fill(Color.accentColor).frame(width: 3).padding(.vertical, 6) }
        }
        .id("t:" + task.id)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .contextMenu { menuItems }
    }

    private var titleLine: some View {
        HStack(spacing: 5) {
            if !task.children.isEmpty {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
            }
            Text(task.label)
                .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.tail)
                .help(task.root.commandLine)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard !task.children.isEmpty else { return }
            withAnimation(.spring(duration: 0.25)) { store.toggleExpanded(task.id) }
        }
    }

    private var metaLine: some View {
        HStack(spacing: 6) {
            LauncherBadge(launcher: task.launcher)
            if task.cwdMissing {
                Pill(text: "Folder deleted", systemName: "trash.fill", tint: .red)
            }
            Text(metaText)
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .monospacedDigit()
        }
    }

    private var metaText: String {
        var parts = [Format.bytes(task.residentBytes)]
        if task.cpuPercent >= 5 { parts.append("CPU " + Format.cpu(task.cpuPercent)) }
        if let tag = task.tags.first { parts.append(tag) }
        return parts.joined(separator: " · ")
    }

    /// Uptime at rest; the action buttons slide in on hover.
    @ViewBuilder
    private var trailing: some View {
        if let busy {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(busy).font(.system(size: 10.5)).foregroundStyle(.secondary)
            }
            .frame(height: 24)
        } else {
            ZStack(alignment: .trailing) {
                Text(Format.uptimeShort(since: task.root.startTime))
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .opacity(showActions ? 0 : 1)
                actions
                    .opacity(showActions ? 1 : 0)
                    .allowsHitTesting(showActions)
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 0) {
            IconButton(systemName: "arrow.clockwise", help: "Restart (in background, output → log)", hoverTint: .accentColor) {
                store.restart(task)
            }
            .disabled(task.cwdMissing)
            IconButton(systemName: "stop.fill", help: "Kill (whole process tree, \(Format.processes(task.processCount)))", hoverTint: .red, size: 11) {
                store.kill(task)
            }
            Menu { menuItems } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 24)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("More")
        }
    }

    @ViewBuilder
    private var menuItems: some View {
        Button("Open in \(AppCatalog.name(for: store.editorBundleID))") { store.openEditor(task.cwd) }
        Button("Open in \(AppCatalog.name(for: store.terminalBundleID))") { store.openTerminal(task.cwd) }
        Divider()
        Button("Restart") { store.restart(task) }
        Button("Restart in Terminal (Live Output)") { store.restartInTerminal(task) }
        if let log = task.logPath { Button("View Output (l)") { store.openLog(log) } }
        Button("Kill") { store.kill(task) }
        Divider()
        Button("Copy Command") { store.copy(task.root.commandLine, label: "Command") }
        Button("Copy PID") { store.copy(String(task.pid), label: "PID") }
        Button("Copy Path") { store.copy(task.cwd, label: "Path") }
        if !task.children.isEmpty {
            Button(expanded ? "Hide Subprocesses" : "Show Subprocesses (\(task.children.count))") {
                store.toggleExpanded(task.id)
            }
        }
        Divider()
        Button("Always Hide This Command") { store.hide(task) }
    }
}

struct ChildList: View {
    @EnvironmentObject var store: AppStore
    let task: DevTask

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(task.children) { child in
                ChildRow(task: task, child: child)
            }
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.04)))
    }
}

struct ChildRow: View {
    @EnvironmentObject var store: AppStore
    let task: DevTask
    let child: ProcInfo
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            Text(Classifier.label(for: child))
                .font(.system(size: 11, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(child.commandLine)
            ForEach(child.uniquePorts, id: \.self) { port in
                Text(verbatim: ":\(port)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color.accentColor)
            }
            Spacer(minLength: 4)
            Text(verbatim: "\(child.pid)")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.tertiary)
            if let busy = store.busy["\(task.id)/\(child.key)"] {
                ProgressView().controlSize(.mini).help(busy)
            } else {
                Button { store.kill(child: child, in: task) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(hovering ? Color.red : Color.secondary.opacity(0.6))
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Kill only this process")
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(hovering ? 0.06 : 0)))
        .onHover { hovering = $0 }
    }
}

// MARK: - Other listeners

struct OthersCard: View {
    @EnvironmentObject var store: AppStore
    let others: [OtherListener]

    private var expanded: Bool { store.othersExpanded || !store.search.isEmpty }

    var body: some View {
        SectionCard {
            Button {
                withAnimation(.spring(duration: 0.25)) { store.othersExpanded.toggle() }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "app.connected.to.app.below.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.07)))
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Other listeners").font(.system(size: 13, weight: .bold))
                        Text("Apps & helper processes with open ports").font(.system(size: 10.5)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("\(others.count)").font(.system(size: 11, weight: .bold)).foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                ForEach(others) { other in
                    Divider().padding(.leading, 50).opacity(0.5)
                    OtherRow(other: other)
                }
            }
        }
    }
}

struct OtherRow: View {
    @EnvironmentObject var store: AppStore
    let other: OtherListener

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Group {
                if let path = other.bundlePath {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: path)).resizable()
                } else {
                    Image(systemName: "terminal").font(.system(size: 13)).foregroundStyle(.secondary)
                }
            }
            .frame(width: 22, height: 22)
            .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(other.name).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                    if other.pids.count > 1 {
                        Text("×\(other.pids.count)").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.secondary)
                    }
                }
                FlowLayout(spacing: 4, lineSpacing: 4) {
                    ForEach(other.ports.prefix(10)) { port in
                        PortChip(port: port) { store.activate(port) }
                    }
                    if other.ports.count > 10 {
                        Text("+\(other.ports.count - 10)").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.secondary)
                            .padding(.vertical, 2.5)
                    }
                }
            }
            Spacer(minLength: 4)
            if let busy = store.busy["other/\(other.id)"] {
                ProgressView().controlSize(.small).help(busy)
            } else {
                ConfirmButton(systemName: "stop.fill", help: "Kill \(other.name)") { store.kill(other: other) }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

// MARK: - Misc

struct ToastView: View {
    let toast: Toast

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: toast.isError ? "exclamationmark.octagon.fill" : "checkmark.circle.fill")
                .foregroundStyle(toast.isError ? Color.red : Color.green)
            Text(toast.text).font(.system(size: 11.5, weight: .medium)).lineLimit(3)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill((toast.isError ? Color.red : Color.green).opacity(0.12)))
    }
}

struct EmptyState: View {
    let searching: Bool
    let hasData: Bool

    var body: some View {
        VStack(spacing: 8) {
            if !hasData {
                ProgressView().controlSize(.small)
                Text("Scanning processes…").font(.system(size: 12)).foregroundStyle(.secondary)
            } else {
                Image(systemName: searching ? "magnifyingglass" : "checkmark.seal.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(searching ? Color.secondary : Color.green)
                Text(searching ? "No matches" : "All quiet – no dev processes")
                    .font(.system(size: 13, weight: .semibold))
                if !searching {
                    Text("As soon as a dev server starts, it shows up here.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }
}
