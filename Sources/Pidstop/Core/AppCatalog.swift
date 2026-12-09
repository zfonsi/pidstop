import AppKit
import Foundation

/// Editors and terminals Pidstop can open a folder in, and how to talk to each of them.
enum AppCatalog {
    enum Role: Sendable { case editor, terminal }

    /// How a folder (and, for terminals, a script) is handed over.
    enum Launch: Hashable, Sendable {
        /// macOS "open" with the folder or `.command` file: Terminal, iTerm and every GUI editor.
        case document
        /// Folders via "open", scripts in a new instance with `-e <script>`.
        case ghostty
        /// Folders via `warp://action/new_window?path=`. Warp can't run commands for other apps,
        /// so scripts open in Terminal instead.
        case warp(scheme: String)
        /// A new instance with these arguments; `{dir}` and `{script}` are filled in.
        case arguments(folder: [String], script: [String])
        /// A terminal editor (`nvim .`) that runs in the chosen terminal.
        case inTerminal(executable: String)
    }

    struct Entry: Identifiable, Hashable, Sendable {
        let bundleID: String
        let name: String
        var launch: Launch = .document
        var id: String { bundleID }

        /// False for terminals that can only open folders – restarts and output then use Terminal.
        var runsScripts: Bool {
            if case .warp = launch { return false }
            return true
        }
    }

    // MARK: Known apps

    static let editors: [Entry] = [
        .init(bundleID: "com.microsoft.VSCode", name: "VS Code"),
        .init(bundleID: "com.todesktop.230313mzl4w4u92", name: "Cursor"),
        .init(bundleID: "com.exafunction.windsurf", name: "Windsurf"),
        .init(bundleID: "dev.zed.Zed", name: "Zed"),
        .init(bundleID: "dev.zed.Zed-Preview", name: "Zed Preview"),
        .init(bundleID: "com.microsoft.VSCodeInsiders", name: "VS Code Insiders"),
        .init(bundleID: "com.vscodium", name: "VSCodium"),
        .init(bundleID: "com.sublimetext.4", name: "Sublime Text"),
        .init(bundleID: "com.sublimetext.3", name: "Sublime Text 3"),
        .init(bundleID: "com.jetbrains.WebStorm", name: "WebStorm"),
        .init(bundleID: "com.jetbrains.intellij", name: "IntelliJ IDEA"),
        .init(bundleID: "com.jetbrains.intellij.ce", name: "IntelliJ IDEA CE"),
        .init(bundleID: "com.jetbrains.pycharm", name: "PyCharm"),
        .init(bundleID: "com.jetbrains.pycharm.ce", name: "PyCharm CE"),
        .init(bundleID: "com.jetbrains.goland", name: "GoLand"),
        .init(bundleID: "com.jetbrains.PhpStorm", name: "PhpStorm"),
        .init(bundleID: "com.jetbrains.rubymine", name: "RubyMine"),
        .init(bundleID: "com.jetbrains.CLion", name: "CLion"),
        .init(bundleID: "com.jetbrains.rider", name: "Rider"),
        .init(bundleID: "com.jetbrains.rustrover", name: "RustRover"),
        .init(bundleID: "com.google.android.studio", name: "Android Studio"),
        .init(bundleID: "com.apple.dt.Xcode", name: "Xcode"),
        .init(bundleID: "com.panic.Nova", name: "Nova"),
        .init(bundleID: "com.barebones.bbedit", name: "BBEdit"),
        .init(bundleID: "com.macromates.TextMate", name: "TextMate"),
        .init(bundleID: "org.vim.MacVim", name: "MacVim"),
        .init(bundleID: "org.gnu.Emacs", name: "Emacs"),
    ]

    static let terminals: [Entry] = [
        .init(bundleID: "com.googlecode.iterm2", name: "iTerm"),
        .init(bundleID: "com.apple.Terminal", name: "Terminal"),
        .init(bundleID: "com.mitchellh.ghostty", name: "Ghostty", launch: .ghostty),
        .init(bundleID: "dev.warp.Warp-Stable", name: "Warp", launch: .warp(scheme: "warp")),
        .init(bundleID: "dev.warp.Warp-Preview", name: "Warp Preview", launch: .warp(scheme: "warppreview")),
        .init(bundleID: "com.github.wez.wezterm", name: "WezTerm",
              launch: .arguments(folder: ["start", "--cwd", "{dir}"], script: ["start", "--cwd", "{dir}", "--", "{script}"])),
        .init(bundleID: "net.kovidgoyal.kitty", name: "kitty",
              launch: .arguments(folder: ["--single-instance", "--directory", "{dir}"],
                                 script: ["--single-instance", "--directory", "{dir}", "{script}"])),
        .init(bundleID: "org.alacritty", name: "Alacritty",
              launch: .arguments(folder: ["--working-directory", "{dir}"], script: ["--working-directory", "{dir}", "-e", "{script}"])),
    ]

    /// Editors that live in the terminal; shown when their binary is found.
    private static let terminalEditorCommands: [(command: String, name: String)] = [
        ("nvim", "Neovim"), ("hx", "Helix"), ("vim", "Vim"),
    ]

    // MARK: Discovery

    private static let appFolders: [String] = {
        let home = NSHomeDirectory()
        return ["/Applications", home + "/Applications", "/Applications/Setapp",
                "/Applications/JetBrains Toolbox", home + "/Applications/JetBrains Toolbox"]
    }()

    /// Editors not known by bundle id: every other JetBrains IDE (EAP and Toolbox builds included)
    /// and VS Code forks found by their app name.
    static let discoveredEditors: [Entry] = {
        let forkNames: Set<String> = ["Trae", "Kiro", "Void", "Positron", "Antigravity", "PearAI", "VSCodium", "Fleet"]
        let skip: Set<String> = ["com.jetbrains.toolbox", "com.jetbrains.gateway"]
        var seen = Set(editors.map(\.bundleID))
        var found: [Entry] = []
        for folder in appFolders {
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: folder) else { continue }
            for item in items.sorted() where item.hasSuffix(".app") {
                let appName = String(item.dropLast(4))
                guard let id = Bundle(path: folder + "/" + item)?.bundleIdentifier, !seen.contains(id) else { continue }
                guard (id.hasPrefix("com.jetbrains.") && !skip.contains(id)) || forkNames.contains(appName) else { continue }
                seen.insert(id)
                found.append(Entry(bundleID: id, name: appName))
            }
        }
        return found
    }()

    static var installedTerminalEditors: [Entry] {
        terminalEditorCommands.compactMap { c in
            findExecutable(c.command).map { Entry(bundleID: "cli:\(c.command)", name: c.name, launch: .inTerminal(executable: $0)) }
        }
    }

    static func findExecutable(_ name: String) -> String? {
        let home = NSHomeDirectory()
        let dirs = ["/opt/homebrew/bin", "/usr/local/bin", home + "/.local/bin", home + "/.nix-profile/bin",
                    "/run/current-system/sw/bin", "/usr/bin"]
        return dirs.map { $0 + "/" + name }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    // MARK: Lookup

    static func isInstalled(_ bundleID: String) -> Bool {
        if bundleID.hasPrefix("cli:") { return installedTerminalEditors.contains { $0.bundleID == bundleID } }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) != nil
    }

    static var installedEditors: [Entry] {
        editors.filter { isInstalled($0.bundleID) } + discoveredEditors + installedTerminalEditors
    }

    static var installedTerminals: [Entry] { terminals.filter { isInstalled($0.bundleID) } }

    static func entry(for bundleID: String) -> Entry? {
        if bundleID.hasPrefix("cli:") { return installedTerminalEditors.first { $0.bundleID == bundleID } }
        return (editors + discoveredEditors + terminals).first { $0.bundleID == bundleID }
    }

    static func name(for bundleID: String) -> String {
        if let entry = entry(for: bundleID) { return entry.name }
        if bundleID.hasPrefix("cli:") { return String(bundleID.dropFirst(4)) }
        return bundleID
    }

    static func icon(for bundleID: String) -> NSImage? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        return NSWorkspace.shared.icon(forFile: url.path)
    }

    /// Whether the `.app` a process runs from is one of our editors or terminals – used to tell
    /// "started in the VS Code terminal" from "started in iTerm".
    static func role(ofAppAt bundlePath: String) -> (role: Role, name: String)? {
        guard let bundle = Bundle(path: bundlePath), let id = bundle.bundleIdentifier else { return nil }
        if let t = terminals.first(where: { $0.bundleID == id }) { return (.terminal, t.name) }
        if let e = (editors + discoveredEditors).first(where: { $0.bundleID == id }) { return (.editor, e.name) }
        if id.hasPrefix("com.jetbrains.") {
            let name = bundle.object(forInfoDictionaryKey: "CFBundleName") as? String
            return (.editor, name ?? ((bundlePath as NSString).lastPathComponent as NSString).deletingPathExtension)
        }
        return nil
    }
}
