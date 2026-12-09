import AppKit
import SwiftUI

struct SettingsPane: View {
    @EnvironmentObject var store: AppStore
    @State private var cliPath: String? = CLIInstaller.installedPath()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                IconButton(systemName: "chevron.left", help: "Zurück") { store.showingSettings = false }
                    .keyboardShortcut(.cancelAction)
                Text("Einstellungen").font(.system(size: 14, weight: .bold))
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 10)
            Divider().opacity(0.6)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    section("Öffnen mit") {
                        appPicker(title: "Editor", selection: $store.editorBundleID, apps: AppCatalog.installedEditors)
                        appPicker(title: "Terminal", selection: $store.terminalBundleID, apps: AppCatalog.installedTerminals)
                    }

                    section("Anzeige") {
                        settingToggle("Weitere Listener (Apps mit offenen Ports) zeigen", isOn: $store.showOtherListeners)
                        settingToggle("MCP-Server & Editor-Hilfsprozesse ohne Port zeigen", isOn: $store.showAgentTools)
                        settingToggle("Beim Login starten", isOn: Binding(
                            get: { store.launchAtLogin },
                            set: { store.setLaunchAtLogin($0) }
                        ))
                    }

                    section("Terminal-Befehl") {
                        HStack(spacing: 8) {
                            Image(systemName: "terminal.fill").foregroundStyle(.secondary)
                            if let cliPath {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("portier").font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    Text(Format.abbreviate(cliPath)).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            } else {
                                Text("Live-TUI im Terminal mit `portier` starten")
                                    .font(.system(size: 11.5))
                                Spacer()
                                Button("Installieren") {
                                    do {
                                        cliPath = try CLIInstaller.install()
                                        store.show("`portier` installiert in \(Format.abbreviate(cliPath ?? ""))")
                                    } catch {
                                        store.show(error.localizedDescription, error: true)
                                    }
                                }
                                .controlSize(.small)
                            }
                        }
                    }

                    section("Ausgeblendete Befehle") {
                        if store.hiddenCommands.isEmpty {
                            Text("Nichts ausgeblendet. Über ⋯ › „Diesen Befehl immer ausblenden“ kannst du Einträge verstecken.")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(store.hiddenCommands, id: \.self) { cmd in
                                HStack {
                                    Text(cmd).font(.system(size: 10.5, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    Button("Einblenden") { store.hiddenCommands.removeAll { $0 == cmd } }
                                        .controlSize(.small)
                                }
                            }
                        }
                    }

                    section("Info") {
                        HStack {
                            Button("Log-Ordner öffnen") { NSWorkspace.shared.open(Paths.logs) }
                            Spacer()
                            Text("Portier \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev")")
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
            .frame(height: 470)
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

/// Puts a `portier` symlink pointing at this binary somewhere on the PATH.
enum CLIInstaller {
    static let candidates = ["/opt/homebrew/bin", "/usr/local/bin", Classifier.home + "/.local/bin"]

    static var executable: String {
        (Bundle.main.executablePath.map { ($0 as NSString).resolvingSymlinksInPath }) ?? CommandLine.arguments[0]
    }

    static func installedPath() -> String? {
        for dir in candidates {
            let link = dir + "/portier"
            if let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: link),
               (dest as NSString).resolvingSymlinksInPath == executable || dest.hasSuffix("Portier.app/Contents/MacOS/Portier") {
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
            let link = dir + "/portier"
            if (try? fm.destinationOfSymbolicLink(atPath: link)) != nil { try fm.removeItem(atPath: link) }
            guard !fm.fileExists(atPath: link) else { continue } // a real file we must not overwrite
            try fm.createSymbolicLink(atPath: link, withDestinationPath: executable)
            return link
        }
        throw ActionError.spawnFailed("Kein beschreibbarer Ordner im PATH gefunden")
    }
}
