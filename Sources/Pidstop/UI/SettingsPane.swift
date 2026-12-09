import AppKit
import Carbon.HIToolbox
import SwiftUI

struct SettingsPane: View {
    @EnvironmentObject var store: AppStore
    @State private var cliPath: String? = CLIInstaller.installedPath()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                IconButton(systemName: "chevron.left", help: "Back") { store.showingSettings = false }
                    .keyboardShortcut(.cancelAction)
                Text("Settings").font(.system(size: 14, weight: .bold))
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 10)
            Divider().opacity(0.6)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    section("Open with") {
                        appPicker(title: "Editor", selection: $store.editorBundleID, apps: AppCatalog.installedEditors)
                        appPicker(title: "Terminal", selection: $store.terminalBundleID, apps: AppCatalog.installedTerminals)
                        if let terminal = AppCatalog.entry(for: store.terminalBundleID), !terminal.runsScripts {
                            Text("\(terminal.name) can't run commands for other apps – restarts and output open in Terminal.")
                                .font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    section("Keyboard shortcut") {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Open Pidstop from anywhere")
                                if !store.hotkeyAvailable {
                                    Text("Already used by another app – pick a different shortcut")
                                        .font(.system(size: 10.5)).foregroundStyle(.red)
                                } else if store.hotkey == .default {
                                    Text("Note: overrides ⌥⌘P (Show Path Bar) in Finder")
                                        .font(.system(size: 10.5)).foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 8)
                            ShortcutRecorder()
                        }
                    }

                    section("Display") {
                        settingToggle("Show other listeners (apps with open ports)", isOn: $store.showOtherListeners)
                        settingToggle("Show MCP servers & editor helpers without a port", isOn: $store.showAgentTools)
                        settingToggle("Launch at login", isOn: Binding(
                            get: { store.launchAtLogin },
                            set: { store.setLaunchAtLogin($0) }
                        ))
                    }

                    section("Terminal command") {
                        HStack(spacing: 8) {
                            Image(systemName: "terminal.fill").foregroundStyle(.secondary)
                            if let cliPath {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("pid").font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    Text(Format.abbreviate(cliPath)).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            } else {
                                Text("Run the live TUI in your terminal with `pid`")
                                    .font(.system(size: 11.5))
                                Spacer()
                                Button("Install") {
                                    do {
                                        cliPath = try CLIInstaller.install()
                                        store.show("`pid` installed at \(Format.abbreviate(cliPath ?? ""))")
                                    } catch {
                                        store.show(error.localizedDescription, error: true)
                                    }
                                }
                                .controlSize(.small)
                            }
                        }
                    }

                    section("Hidden commands") {
                        if store.hiddenCommands.isEmpty {
                            Text("Nothing hidden. Use ⋯ › “Always Hide This Command” to hide entries.")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(store.hiddenCommands, id: \.self) { cmd in
                                HStack {
                                    Text(cmd).font(.system(size: 10.5, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    Button("Unhide") { store.hiddenCommands.removeAll { $0 == cmd } }
                                        .controlSize(.small)
                                }
                            }
                        }
                    }

                    section("About") {
                        HStack {
                            Button("Open Log Folder") { NSWorkspace.shared.open(Paths.logs) }
                            Spacer()
                            Text("Pidstop \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev")")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.tertiary)
                        }
                        .controlSize(.small)
                    }
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .padding(14)
            }
            .frame(height: 520)
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased())
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 9) { content() }
                .font(.system(size: 12))
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.04)))
        }
    }

    private func settingToggle(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack {
            Text(title)
            Spacer(minLength: 8)
            Toggle("", isOn: isOn).labelsHidden()
        }
    }

    private func appPicker(title: String, selection: Binding<String>, apps: [AppCatalog.Entry]) -> some View {
        HStack {
            Text(title)
            Spacer()
            Picker("", selection: selection) {
                ForEach(apps) { app in
                    HStack {
                        if let icon = AppCatalog.icon(for: app.bundleID) {
                            Image(nsImage: resized(icon))
                        }
                        Text(app.name)
                    }
                    .tag(app.bundleID)
                }
            }
            .labelsHidden()
            .fixedSize()
        }
    }

    private func resized(_ image: NSImage) -> NSImage {
        let copy = image.copy() as! NSImage
        copy.size = NSSize(width: 16, height: 16)
        return copy
    }
}

/// Puts a `pid` symlink pointing at this binary somewhere on the PATH.
enum CLIInstaller {
    static let candidates = ["/opt/homebrew/bin", "/usr/local/bin", Classifier.home + "/.local/bin"]

    static var executable: String {
        (Bundle.main.executablePath.map { ($0 as NSString).resolvingSymlinksInPath }) ?? CommandLine.arguments[0]
    }

    static func installedPath() -> String? {
        for dir in candidates {
            let link = dir + "/pid"
            if let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: link),
               (dest as NSString).resolvingSymlinksInPath == executable || dest.hasSuffix("Pidstop.app/Contents/MacOS/Pidstop") {
                return link
            }
        }
        return nil
    }

    static func install() throws -> String {
        let fm = FileManager.default
        for dir in candidates {
            var isDir: ObjCBool = false
            if dir.hasSuffix(".local/bin") && !fm.fileExists(atPath: dir) {
                try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
            }
            guard fm.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue, fm.isWritableFile(atPath: dir) else { continue }
            let link = dir + "/pid"
            if (try? fm.destinationOfSymbolicLink(atPath: link)) != nil { try fm.removeItem(atPath: link) }
            guard !fm.fileExists(atPath: link) else { continue } // a real file we must not overwrite
            try fm.createSymbolicLink(atPath: link, withDestinationPath: executable)
            return link
        }
        throw ActionError.spawnFailed("No writable folder found in PATH")
    }
}

/// Click, then press a key combination. ⎋ cancels, ⌫ switches the shortcut off.
struct ShortcutRecorder: View {
    @EnvironmentObject var store: AppStore
    @State private var recording = false
    @State private var monitor: Any?

    var body: some View {
        HStack(spacing: 4) {
            Button(action: { recording ? stop() : start() }) {
                Text(recording ? "Press shortcut…" : (store.hotkey?.display ?? "Off"))
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(recording ? Color.accentColor : (store.hotkey == nil ? .secondary : .primary))
                    .frame(minWidth: 70)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(recording ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.07)))
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(recording ? Color.accentColor : .clear, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help(recording ? "⎋ cancel · ⌫ turn off" : "Click, then press a new shortcut")
            if store.hotkey != nil && !recording {
                IconButton(systemName: "xmark.circle.fill", help: "Turn off shortcut", size: 11) { store.hotkey = nil }
            } else if store.hotkey == nil && !recording {
                IconButton(systemName: "arrow.uturn.backward", help: "Reset to ⌥⌘P", size: 11) { store.hotkey = .default }
            }
        }
        .onDisappear { stop() }
    }

    private func start() {
        recording = true
        GlobalHotKey.shared.unregister()   // so pressing the current combo gets recorded instead of toggling
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let mods = event.modifierFlags.intersection(Shortcut.relevantModifiers)
            switch Int(event.keyCode) {
            case kVK_Escape where mods.isEmpty:
                stop()
            case kVK_Delete where mods.isEmpty, kVK_ForwardDelete where mods.isEmpty:
                store.hotkey = nil
                stop()
            default:
                let shortcut = Shortcut(keyCode: UInt32(event.keyCode), modifiers: mods)
                // Plain letters would fire while typing anywhere — require ⌘, ⌥ or ⌃ (F-keys are fine alone).
                guard shortcut.isFunctionKey || !mods.subtracting(.shift).isEmpty else {
                    NSSound.beep()
                    return nil
                }
                store.hotkey = shortcut
                stop()
            }
            return nil
        }
    }

    private func stop() {
        guard recording || monitor != nil else { return }
        recording = false
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        store.applyHotkey()
    }
}
