import AppKit
import Combine
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var store: AppStore!
    private var cancellables = Set<AnyCancellable>()
    /// Watches clicks in other apps / on the desktop while the popover is open.
    private var outsideClickMonitor: Any?
    private var keyMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated { setUp() }
    }

    @MainActor
    private func setUp() {
        store = AppStore()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            let image = NSImage(systemSymbolName: "stopwatch", accessibilityDescription: "Pidstop")?
                .withSymbolConfiguration(.init(pointSize: 14, weight: .semibold))
            image?.isTemplate = true
            button.image = image
            button.imagePosition = .imageLeading
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        let hosting = NSHostingController(rootView: PopoverView().environmentObject(store))
        hosting.sizingOptions = [.preferredContentSize]
        popover.contentViewController = hosting
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        store.closePopover = { [weak self] in self?.popover.performClose(nil) }
        // `.transient` alone misses clicks when the app never became active (menu bar apps, ⌘-Tab …).
        NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)
            .sink { [weak self] _ in
                guard let self, self.popover.isShown else { return }
                self.popover.performClose(nil)
            }
            .store(in: &cancellables)
        store.$snapshot
            .receive(on: RunLoop.main)
            .sink { [weak self] snap in self?.updateButton(snap) }
            .store(in: &cancellables)
        store.start()

        GlobalHotKey.shared.onPress = { [weak self] in self?.togglePopover(focusSearch: true) }
        store.applyHotkey()

        if CommandLine.arguments.contains("--window") { showDebugWindow() }
        if let idx = CommandLine.arguments.firstIndex(of: "--snapshot"), idx + 1 < CommandLine.arguments.count {
            renderSnapshot(to: CommandLine.arguments[idx + 1])
        }
    }

    /// Dev aid: renders the popover UI into a PNG (no screen-recording permission needed), then quits.
    /// Extra flags: --expand-first, --others, --settings, --search <text>, --collapse-all, --sort <mode>, --select <n>, --kill-confirm, --dark
    @MainActor
    private func renderSnapshot(to path: String) {
        let args = CommandLine.arguments
        if args.contains("--dark") { NSApp.appearance = NSAppearance(named: .darkAqua) }
        showDebugWindow()
        debugWindow?.setFrameOrigin(NSPoint(x: -4000, y: -4000))
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [self] in
            if args.contains("--expand-first"), let first = store.snapshot.tasks.first(where: { !$0.children.isEmpty }) {
                store.expanded.insert(first.id)
            }
            if args.contains("--others") { store.othersExpanded = true }
            if args.contains("--settings") { store.showingSettings = true }
            let savedCollapsed = Settings.collapsedGroups
            let savedSort = Settings.groupSort
            if args.contains("--collapse-all") { store.toggleAllGroups() }
            if let i = args.firstIndex(of: "--select"), i + 1 < args.count, let n = Int(args[i + 1]) {
                let ids = store.navigationIDs
                if ids.indices.contains(n) { store.selection = ids[n] }
            }
            // simulated key presses, e.g. --keys down,down,left,x,right — exercises KeyboardNavigation
            if let i = args.firstIndex(of: "--keys"), i + 1 < args.count {
                let codes: [String: UInt16] = ["down": 125, "up": 126, "left": 123, "right": 124, "enter": 36, "esc": 53, "tab": 48, "backtab": 48]
                var searchFocused = args.contains("--search-focused")
                for token in args[i + 1].split(separator: ",").map(String.init) {
                    let code = codes[token] ?? 0
                    let chars = token == "comma" ? "," : (codes[token] == nil ? token : "")
                    guard let ev = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: token == "backtab" ? .shift : [], timestamp: 0, windowNumber: 0,
                                                    context: nil, characters: chars, charactersIgnoringModifiers: chars,
                                                    isARepeat: false, keyCode: code) else { continue }
                    let handled = store.handleKey(ev, searchFocused: searchFocused)
                    if handled, ["down", "enter", "tab"].contains(token) { searchFocused = false }
                    print("key \(token): \(handled ? "handled" : "→ Suchfeld") · Auswahl \(store.selection ?? "–") · Bestätigung \(store.killRequest?.title ?? "–") · Einstellungen \(store.showingSettings ? "offen" : "zu")")
                }
            }
            if args.contains("--kill-confirm") {
                store.killRequest = KillRequest(title: "„pnpm dev“ beenden?", detail: "4 Prozesse · :3000 :6379 :8000 :9000") {}
            }
            if let i = args.firstIndex(of: "--sort"), i + 1 < args.count, let mode = GroupSort(rawValue: args[i + 1]) {
                store.groupSort = mode
            }
            if let i = args.firstIndex(of: "--search"), i + 1 < args.count { store.search = args[i + 1] }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [self] in
                guard let window = debugWindow, let view = window.contentView?.superview ?? window.contentView else { exit(1) }
                view.layoutSubtreeIfNeeded()
                view.displayIfNeeded()
                let scale = window.backingScaleFactor
                let size = view.bounds.size
                guard let layer = view.layer,
                      let ctx = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale),
                                          bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { exit(1) }
                ctx.scaleBy(x: scale, y: scale)
                ctx.setFillColor(NSColor.windowBackgroundColor.cgColor)
                ctx.fill(CGRect(origin: .zero, size: size))
                layer.render(in: ctx)
                if let image = ctx.makeImage() {
                    let rep = NSBitmapImageRep(cgImage: image)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                }
                print("window frame: \(window.frame)")
                Settings.collapsedGroups = savedCollapsed   // snapshots must not change the user's state
                Settings.groupSort = savedSort
                exit(0)
            }
        }
    }

    /// Dev aid: the popover content in a normal window (for screenshots / UI work).
    private var debugWindow: NSWindow?
    @MainActor
    private func showDebugWindow() {
        let hosting = NSHostingController(rootView: PopoverView().environmentObject(store))
        hosting.sizingOptions = [.preferredContentSize]
        let window = NSWindow(contentViewController: hosting)
        window.title = "Pidstop"
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.center()
        window.orderFrontRegardless()
        debugWindow = window
        store.isVisible = true
    }

    private func updateButton(_ snap: Snapshot) {
        guard let button = statusItem.button else { return }
        let count = snap.taskCount
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        button.attributedTitle = NSAttributedString(string: count > 0 ? " \(count)" : "", attributes: [.font: font])
        button.toolTip = count == 1 ? "1 Dev-Prozess läuft" : "\(count) Dev-Prozesse laufen"
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            showContextMenu()
            return
        }
        togglePopover(focusSearch: false)
    }

    private func togglePopover(focusSearch: Bool) {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        MainActor.assumeIsolated {
            store.isVisible = true
            store.refresh()   // also picks up settings changed in `pid`
        }
        NSApp.activate()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        startOutsideClickMonitor()
        startKeyMonitor()
        if focusSearch {
            MainActor.assumeIsolated { store.focusSearchTick += 1 }
        }
    }

    private func showContextMenu() {
        let menu = NSMenu()
        menu.addItem(withTitle: "Aktualisieren", action: #selector(refreshNow), keyEquivalent: "r").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Pidstop beenden", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func refreshNow() {
        MainActor.assumeIsolated { store.refresh() }
    }

    /// Global mouse monitors need no permission (only key monitors do). Clicks inside our own
    /// windows — the popover and the status item — never reach a global monitor.
    private func startOutsideClickMonitor() {
        stopOutsideClickMonitor()
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            guard let self, self.popover.isShown else { return }
            self.popover.performClose(nil)
        }
    }

    /// Arrow keys, shortcuts and esc while the popover is open (see KeyboardNavigation.swift).
    private func startKeyMonitor() {
        stopKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.popover.isShown,
                  let window = self.popover.contentViewController?.view.window, event.window === window else { return event }
            let searchFocused = window.firstResponder is NSTextView    // the search field's field editor
            let handled = MainActor.assumeIsolated { self.store.handleKey(event, searchFocused: searchFocused) }
            return handled ? nil : event
        }
    }

    private func stopKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    private func stopOutsideClickMonitor() {
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        outsideClickMonitor = nil
    }

    func popoverDidClose(_ notification: Notification) {
        stopOutsideClickMonitor()
        stopKeyMonitor()
        MainActor.assumeIsolated {
            store.isVisible = false
            store.search = ""
            store.selection = nil
            store.killRequest = nil
        }
    }
}
